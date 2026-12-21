import AppKit
import OxEarthClient
import OxEarthCore
import SwiftUI

final class KeyablePillPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// The persisted "Show in Dock" choice. A Dock icon gives a full App menu and Quit even when the menu-bar icon is
/// hidden behind a MacBook notch. Off by default for clean menu-bar mode.
enum DockPresence {
    static let defaultsKey = "oxearth.ui.showInDock"

    static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: defaultsKey) }
        set { UserDefaults.standard.set(newValue, forKey: defaultsKey) }
    }

    /// Switches the live activation policy; `.regular` shows the Dock icon and App menu, `.accessory` hides them.
    @MainActor
    static func apply(_ showInDock: Bool) {
        NSApp.setActivationPolicy(showInDock ? .regular : .accessory)
    }
}

@MainActor
final class PillUIState: ObservableObject {
    @Published var inputText: String = ""
    @Published var orbPhase: Double = 0.0
    @Published var copiedAnswer: Bool = false
    /// Shown under the pill so the hint always matches the shortcut the user actually chose.
    @Published var commandPillHint: String = "⌥Space"

    private var clockTimer: Timer?

    func copyAnswer(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        copiedAnswer = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            self?.copiedAnswer = false
        }
    }

    /// Lightweight 24 Hz clock that animates the pill's orb. Runs only while the pill is on screen.
    func startClock() {
        guard clockTimer == nil else { return }
        let t = Timer(timeInterval: 1.0 / 24.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.orbPhase += 1.0 / 24.0
            }
        }
        RunLoop.main.add(t, forMode: .common)
        clockTimer = t
    }

    func stopClock() {
        clockTimer?.invalidate()
        clockTimer = nil
    }
}

/// Floating `⌥Space` Command Pill (ZERO bare `@State`).
struct CommandPillView: View {
    @ObservedObject var brain: BrainBridge
    @ObservedObject var voice: VoiceEngine
    @ObservedObject var ui: PillUIState
    let onSubmitCommand: (String, String?) -> Void
    let onCancelVoiceOrDismiss: () -> Void
    let onOpenSettings: () -> Void
    let onQuit: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let p = OxAtlas.legacyPalette(for: colorScheme)
        let orbState: OrbState = voice.isListening ? .listening : OrbState.from(brain.companionState)

        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Button(action: {
                    voice.toggle { spoken in
                        ui.inputText = spoken
                        submit()
                    }
                }) {
                    MeridianOrbView(
                        state: orbState,
                        size: 28,
                        micLevel: voice.micLevel,
                        phase: ui.orbPhase
                    )
                    .frame(width: 38, height: 34)
                }
                .buttonStyle(.plain)
                .help("Click for on-device voice command")

                TextField("Ask OxEarth to act, search, or watch…", text: $ui.inputText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15.5, weight: .medium, design: .rounded))
                    .foregroundColor(p.inkPrimary)
                    .onSubmit { submit() }
                    .onChange(of: voice.transcript) { _, newVal in
                        if !newVal.isEmpty { ui.inputText = newVal }
                    }

                Button(action: submit) {
                    Text("Run")
                        .font(OxTheme.Typography.subhead)
                        .foregroundColor(p.onAccent)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: OxTheme.Radius.sm, style: .continuous)
                                .fill(p.buttonEmerald)
                        )
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.return, modifiers: [])
            }

            HStack(spacing: 8) {
                HStack(spacing: 3) {
                    ForEach(OxMode.allCases) { m in
                        let sel = brain.mode == m
                        Button(action: { brain.setMode(m) }) {
                            Text(m.label)
                                .font(OxTheme.Typography.caption)
                                .foregroundColor(sel ? (p.isDark ? p.surface : .white) : p.inkSecondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(
                                    RoundedRectangle(cornerRadius: OxTheme.Radius.xs, style: .continuous)
                                        .fill(sel ? p.inkPrimary : Color.clear)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(2.5)
                .background(
                    RoundedRectangle(cornerRadius: OxTheme.Radius.xs + 2, style: .continuous)
                        .fill(p.sunken)
                )

                Button(action: { brain.parallelBrowserOrbit.toggle() }) {
                    HStack(spacing: 4) {
                        Image(systemName: "atom")
                            .font(.system(size: 10, weight: .bold))
                        Text("Parallel Browser")
                            .font(OxTheme.Typography.micro)
                    }
                    .foregroundColor(brain.parallelBrowserOrbit ? p.stratosphereSapphire : p.inkSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4.5)
                    .background(
                        Capsule()
                            .fill(brain.parallelBrowserOrbit ? p.sapphireWash : p.lifted)
                            .overlay(Capsule().stroke(brain.parallelBrowserOrbit ? p.stratosphereSapphire.opacity(0.4) : p.hairline, lineWidth: 1))
                    )
                }
                .buttonStyle(.plain)

                Spacer()

                Text("\(ui.commandPillHint) · Esc×2 stops")
                    .font(OxTheme.Typography.monoSmall)
                    .foregroundColor(p.inkTertiary)

                Button(action: onOpenSettings) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(p.inkSecondary)
                        .padding(5)
                        .background(Circle().fill(p.lifted))
                }
                .buttonStyle(.plain)
                .help("Settings (⌘,)")

                Button(action: onQuit) {
                    HStack(spacing: 3) {
                        Image(systemName: "power")
                            .font(.system(size: 10, weight: .bold))
                        Text("Quit")
                            .font(OxTheme.Typography.micro)
                    }
                    .foregroundColor(p.coralCutaway)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3.5)
                    .background(
                        Capsule()
                            .fill(p.lifted)
                            .overlay(Capsule().stroke(p.coralCutaway.opacity(0.35), lineWidth: 1))
                    )
                }
                .buttonStyle(.plain)
                .keyboardShortcut("q", modifiers: .command)
                .help("Quit OxEarth (⌘Q)")
            }

            if voice.isListening {
                listeningStrip(p)
            } else if let vErr = voice.errorText, !vErr.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "mic.slash.fill")
                        .foregroundColor(p.coralCutaway)
                    Text(vErr)
                        .font(OxTheme.Typography.caption)
                        .foregroundColor(p.coralCutaway)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                }
            } else if !brain.lastAnswer.isEmpty {
                fullAnswerBox(p, text: brain.lastAnswer, ok: brain.lastTaskOK)
            } else if !brain.lastSummary.isEmpty {
                fullAnswerBox(p, text: brain.lastSummary, ok: brain.lastTaskOK)
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: OxTheme.Radius.lg + 2, style: .continuous)
                .fill(p.surface.opacity(0.97))
                .overlay(
                    RoundedRectangle(cornerRadius: OxTheme.Radius.lg + 2, style: .continuous)
                        .stroke(p.strongHairline, lineWidth: 1)
                )
        )
        .shadow(color: Color.black.opacity(p.isDark ? 0.45 : 0.16), radius: 24, y: 10)
        .frame(width: 604)
    }

    private var listeningHint: String {
        switch voice.interactionMode {
        case .pushToTalk: return "Listening… talk as long as you like, then release your Push-to-Talk key to send."
        case .handsFree: return "Listening… pause to run, press Return to run now, or Esc to cancel."
        case .liveDuplex: return "Live conversation… just talk. Your voice interrupts the reply."
        }
    }

    /// Hands-free only: the countdown to auto-send, and a button to buy more thinking time.
    @ViewBuilder
    private func listeningStrip(_ p: OxTheme.Palette) -> some View {
        let handsFree = voice.interactionMode == .handsFree
        let progress = min(1.0, max(0.0, voice.endpointProgress))
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: "waveform")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(p.meridianEmerald)
                Text(listeningHint)
                    .font(OxTheme.Typography.caption)
                    .foregroundColor(p.meridianEmerald)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                if handsFree {
                    Button(action: { voice.keepListening() }) {
                        Text("Keep Listening")
                            .font(OxTheme.Typography.micro)
                            .foregroundColor(p.onAccent)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(p.buttonSapphire))
                    }
                    .buttonStyle(.plain)
                    .help("I'm still thinking. Give me more time.")
                }
                Button("Cancel") { onCancelVoiceOrDismiss() }
                    .font(OxTheme.Typography.micro)
                    .foregroundColor(p.inkSecondary)
                    .buttonStyle(.plain)
                    .keyboardShortcut(.escape, modifiers: [])
            }
            if handsFree {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(p.sunken)
                        Capsule()
                            .fill(progress > 0.75 ? p.amberHold : p.stratosphereSapphire)
                            .frame(width: max(0, geo.size.width * progress))
                    }
                }
                .frame(height: 4)
                .accessibilityLabel("Time until your command is sent")
                .accessibilityValue("\(Int(progress * 100)) percent")
            }
        }
    }

    @ViewBuilder
    private func fullAnswerBox(_ p: OxTheme.Palette, text: String, ok: Bool) -> some View {
        let accent = ok ? p.meridianEmerald : p.coralCutaway
        let wash = ok ? p.emeraldWash : p.coralWash
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .font(.system(size: 11.5))
                    .foregroundColor(accent)
                Text(ok ? "ANSWER" : "WHAT HAPPENED")
                    .font(OxTheme.Typography.micro)
                    .foregroundColor(accent)
                Spacer()
                Button(action: { ui.copyAnswer(text) }) {
                    Text(ui.copiedAnswer ? "Copied" : "Copy")
                        .font(OxTheme.Typography.micro)
                        .foregroundColor(p.inkPrimary)
                        .padding(.horizontal, 8)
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
                    .font(OxTheme.Typography.body)
                    .foregroundColor(p.inkPrimary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 200)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: OxTheme.Radius.sm, style: .continuous)
                .fill(wash)
                .overlay(
                    RoundedRectangle(cornerRadius: OxTheme.Radius.sm, style: .continuous)
                        .stroke(accent.opacity(0.28), lineWidth: 1)
                )
        )
    }

    private func submit() {
        if voice.isListening { voice.cancelListening() }
        let q = ui.inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        ui.inputText = ""
        let lane = brain.parallelBrowserOrbit ? "cdp" : nil
        onSubmitCommand(q, lane)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate {
    let brain = BrainBridge()
    let voice = VoiceEngine()
    let pillUI = PillUIState()
    let popoverUI = PopoverViewModel()
    let hotkeys = GlobalHotkeyAndKillSwitch()
    let shortcutModel = ShortcutSettingsModel()
    let historyModel = HistoryViewModel()
    private(set) lazy var settingsModel = SettingsViewModel(brain: brain, voice: voice, shortcuts: shortcutModel)

    private var shortcutManager: ShortcutHotkeyManager?
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var pillPanel: KeyablePillPanel?
    private var onboardingWindow: NSWindow?
    private var onboardingModel: OnboardingViewModel?
    private var settingsWindow: NSWindow?
    private var historyWindow: NSWindow?
    private var previousApp: NSRunningApplication?

    func applicationDidFinishLaunching(_ notification: Notification) {
        DockPresence.apply(DockPresence.isEnabled)
        setupMainMenu()
        setupMenuBar()
        setupFloatingPill()

        // Pipe live 48 kHz voice RMS energy straight into the Meridian Orb's concentric ripples!
        voice.onMicLevel = { [weak self] level in
            self?.brain.overlay.updateMicLevel(level)
        }

        // Wire urgent voice "stop" / "stop here" mid-run directly to the instant kill switch!
        voice.hasActiveTask = { [weak self] in
            guard let self else { return false }
            return self.brain.activeOrbitCount > 0 || self.brain.companionState == .working || self.brain.companionState == .thinking
        }
        voice.onUrgentStop = { [weak self] reason in
            self?.performKill(reason: reason)
        }

        // Wire Live Duplex PCM stream & local barge-in end-to-end into BrainBridge -> DuplexLiveAgent!
        voice.onLivePCMChunk = { [weak self] pcm in
            Task { @MainActor [weak self] in
                self?.brain.sendLiveAudioPCM(pcm)
            }
        }
        voice.onBargeIn = {
            SpeechSynthesizer.shared.bargeInStop()
        }
        brain.onLiveFlush = {
            SpeechSynthesizer.shared.bargeInStop()
        }
        brain.onVoiceTranscript = { [weak self] text, _ in
            guard let self else { return }
            self.pillUI.inputText = text
        }

        // Final transcript of any dictation that began from the "Hey Earth" wake word.
        voice.onDictationFinal = { [weak self] spoken in
            guard let self else { return }
            self.pillUI.inputText = ""
            let lane = self.brain.parallelBrowserOrbit ? "cdp" : nil
            self.dispatchCommandAfterRestoringFocus(spoken, lane: lane)
        }

        // Strict Siri-style "Hey Earth" wake word: VoiceEngine has ALREADY switched in place into dictation on the
        // same running audio tap, so only the floating pill is shown here (never a second `voice.start`).
        voice.onWakeWordDetected = { [weak self] trailing in
            guard let self else { return }
            SpeechSynthesizer.shared.bargeInStop()
            self.popover?.performClose(nil)
            self.pillUI.inputText = trailing
            self.showCommandPill()
        }

        // When a Q&A answer or error finishes while the popover is closed, surface the full readable answer cleanly!
        brain.onAnswerReady = { [weak self] ok, text, stepsCount in
            guard let self else { return }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let popoverOpen = self.popover?.isShown == true
            // Automatically show the floating readable Answer Card on pure Q&A (0 OS steps), long answers, or failures
            if !popoverOpen && (stepsCount == 0 || trimmed.count > 90 || !ok) {
                self.showCommandPill(preservePreviousApp: true)
            }
            self.speakReply(trimmed)
        }

        // Built-in ⌥Space and ⌘⇧O only toggle the pill while they are still the chosen Command Pill shortcut.
        hotkeys.onToggleCommandPill = { [weak self] in
            guard let self, self.shortcutManager?.builtInCommandPillActive ?? true else { return }
            self.toggleCommandPill()
        }
        hotkeys.onKillSwitch = { [weak self] reason in
            self?.performKill(reason: reason)
        }
        // Push-to-Talk: hold to listen with no cutoff, release to send.
        hotkeys.onPushToTalkDown = { [weak self] in self?.pushToTalkDown() }
        hotkeys.onPushToTalkUp = { [weak self] in self?.pushToTalkUp() }
        hotkeys.isDrivingActive = { [weak self] in
            guard let self else { return false }
            return self.brain.mode == .drive
                && (self.brain.activeOrbitCount > 0 || self.brain.companionState == .working)
        }
        hotkeys.start()

        // Customized shortcuts (Push-to-Talk, Command Pill, Kill Switch) are applied after the base hotkeys start.
        let manager = ShortcutHotkeyManager(model: shortcutModel, hotkeys: hotkeys)
        manager.onPushToTalkDown = { [weak self] in self?.pushToTalkDown() }
        manager.onPushToTalkUp = { [weak self] in self?.pushToTalkUp() }
        manager.onToggleCommandPill = { [weak self] in self?.toggleCommandPill() }
        manager.onKill = { [weak self] reason in self?.performKill(reason: reason) }
        manager.applyAll()
        self.shortcutManager = manager
        shortcutModel.onChange = { [weak self] action in
            self?.shortcutManager?.apply(action)
            self?.refreshShortcutHints()
        }
        refreshShortcutHints()

        brain.start()
        voice.startWakeStandbyIfEnabled()

        let hasOnboarded = UserDefaults.standard.bool(forKey: "oxearth.onboarded.v2")
        if !hasOnboarded {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.openOnboardingWindow()
            }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                self?.showCommandPill()
            }
        }
    }

    /// Clicking the Dock icon while no OxEarth window is open brings up the Command Pill.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if DockPresence.isEnabled, !flag {
            showCommandPill()
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        SpeechSynthesizer.shared.bargeInStop()
        voice.shutdown()
        pillUI.stopClock()
        popoverUI.stopClock()
        onboardingModel?.stopTimers()
        settingsModel.stopPolling()
        shortcutModel.cancelRecording()
        hotkeys.stop()
        brain.stop()
    }

    // MARK: - NSPopoverDelegate (clock runs only while the popover is visible)

    func popoverWillShow(_ notification: Notification) {
        popoverUI.startClock()
    }

    func popoverDidClose(_ notification: Notification) {
        popoverUI.stopClock()
        if voice.isListening {
            voice.cancelListening()
        }
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow else { return }
        if closing === onboardingWindow {
            onboardingModel?.stopTimers()
        } else if closing === settingsWindow {
            settingsModel.stopPolling()
            shortcutModel.cancelRecording()
        }
    }

    // MARK: - Voice, shortcuts and replies

    /// Push-to-Talk key down: stop any spoken reply at once, then listen with no silence timeout.
    private func pushToTalkDown() {
        SpeechSynthesizer.shared.bargeInStop()
        if voice.isListening || voice.isStarting { voice.cancelListening() }
        rememberFrontmostApp()
        brain.overlay.updateStatus(state: .listening, label: "Listening… release to send")
        voice.beginPushToTalk { [weak self] spoken in
            guard let self else { return }
            self.pillUI.inputText = ""
            let lane = self.brain.parallelBrowserOrbit ? "cdp" : nil
            self.dispatchCommandAfterRestoringFocus(spoken, lane: lane)
        }
    }

    /// Push-to-Talk key up: send everything that was said.
    private func pushToTalkUp() {
        voice.endPushToTalk()
        if brain.activeOrbitCount == 0 && brain.pendingConfirmQueue.isEmpty {
            brain.overlay.updateStatus(state: .idle, label: "")
        }
    }

    /// Stops listening, speech and every running task.
    private func performKill(reason: String) {
        SpeechSynthesizer.shared.bargeInStop()
        voice.cancelListening()
        brain.stopTask(orbitId: nil, reason: reason)
    }

    /// Reads a finished answer aloud when the user asked for spoken replies. Any later speech or shortcut interrupts it.
    private func speakReply(_ text: String) {
        guard OxPreferences.spokenReplies else { return }
        let plain = text
            .replacingOccurrences(of: "```", with: " ")
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "#", with: "")
        let clipped = plain.count > 600 ? String(plain.prefix(600)) + "…" : plain
        SpeechSynthesizer.shared.speak(clipped)
    }

    private func refreshShortcutHints() {
        let pill = shortcutModel.chord(for: .commandPill).display
        pillUI.commandPillHint = pill
        popoverUI.commandPillHint = pill
    }

    private func rememberFrontmostApp() {
        let front = NSWorkspace.shared.frontmostApplication
        if let f = front, f.bundleIdentifier != Bundle.main.bundleIdentifier {
            self.previousApp = f
        }
    }

    /// Exact app-lifecycle quit command (voice or chat: "quit", "quit oxearth", "exit oxearth", "close oxearth").
    private static func isQuitCommand(_ raw: String) -> Bool {
        let cleaned = raw
            .lowercased()
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        return ["quit", "quit oxearth", "exit oxearth", "close oxearth", "shut down oxearth", "shutdown oxearth"].contains(cleaned)
    }

    /// Dismiss OxEarth UI, return focus to the user's real target app first (unless running a parallel browser task), then execute!
    private func dispatchCommandAfterRestoringFocus(_ text: String, lane: String?) {
        if Self.isQuitCommand(text) {
            NSApp.terminate(nil)
            return
        }
        if VoiceEngine.isStopPhrase(text) {
            performKill(reason: "Stopped by user")
            return
        }
        hideCommandPill()
        popover?.performClose(nil)
        if lane != "cdp" && lane != "parallel_cdp" {
            if let prev = previousApp, !prev.isTerminated {
                prev.activate(options: [])
            } else {
                NSApp.hide(nil)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
            self?.brain.runTask(text, lane: lane)
        }
    }

    private func setupMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.autosaveName = "dev.oxearth.statusItem"
        item.isVisible = true
        if let btn = item.button {
            btn.image = NSImage(systemSymbolName: "globe.americas.fill", accessibilityDescription: "OxEarth")
            btn.action = #selector(togglePopover)
            btn.target = self
        }
        self.statusItem = item

        let pop = NSPopover()
        pop.behavior = .transient
        pop.delegate = self
        pop.contentViewController = NSHostingController(
            rootView: PopoverView(
                brain: brain,
                voice: voice,
                ui: popoverUI,
                onSubmitCommand: { [weak self] q, lane in
                    self?.dispatchCommandAfterRestoringFocus(q, lane: lane)
                },
                onOpenPill: { [weak self] in
                    self?.popover?.performClose(nil)
                    self?.showCommandPill()
                },
                onOpenOnboarding: { [weak self] in
                    self?.popover?.performClose(nil)
                    self?.openOnboardingWindow()
                },
                onQuit: { NSApp.terminate(nil) },
                onOpenSettings: { [weak self] in
                    self?.popover?.performClose(nil)
                    self?.openSettings()
                },
                onOpenHistory: { [weak self] in
                    self?.popover?.performClose(nil)
                    self?.openHistory()
                }
            )
        )
        self.popover = pop
    }

    // MARK: - Menus and windows

    /// The main menu is the full App menu once "Show in Dock" is on (About, Settings, History, Hide, Quit), and it always
    /// supplies ⌘, ⌘Y and the Edit shortcuts (⌘C/⌘V…) that text fields in Settings and the pill rely on.
    private func setupMainMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "OxEarth")
        let about = appMenu.addItem(withTitle: "About OxEarth", action: #selector(showAbout), keyEquivalent: "")
        about.target = self
        appMenu.addItem(.separator())
        let settings = appMenu.addItem(withTitle: "Settings…", action: #selector(openSettingsAction), keyEquivalent: ",")
        settings.target = self
        let history = appMenu.addItem(withTitle: "History", action: #selector(openHistoryAction), keyEquivalent: "y")
        history.keyEquivalentModifierMask = [.command]
        history.target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide OxEarth", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit OxEarth", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        main.addItem(editItem)

        NSApp.mainMenu = main
    }

    @objc private func openSettingsAction() { openSettings() }
    @objc private func openHistoryAction() { openHistory() }
    @objc private func showAbout() {
        settingsModel.tab = .about
        openSettings()
    }

    /// Opens (or re-focuses) the 7-tab Settings window.
    func openSettings() {
        if let existing = settingsWindow {
            settingsModel.reloadAll()
            settingsModel.startPolling()
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 840, height: 620),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = "OxEarth Settings"
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.contentView = NSHostingView(
            rootView: SettingsView(model: settingsModel, voice: voice, brain: brain, shortcuts: shortcutModel)
        )
        win.center()
        settingsWindow = win
        settingsModel.reloadAll()
        settingsModel.startPolling()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Opens (or re-focuses) the searchable task History window.
    func openHistory() {
        if let existing = historyWindow {
            historyModel.reload()
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 640),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = "OxEarth History"
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.contentView = NSHostingView(rootView: HistoryView(model: historyModel, brain: brain))
        win.center()
        historyWindow = win
        historyModel.reload()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func setupFloatingPill() {
        let panel = KeyablePillPanel(
            contentRect: NSRect(x: 0, y: 0, width: 604, height: 128),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = true
        panel.hasShadow = false

        let host = NSHostingView(
            rootView: CommandPillView(
                brain: brain,
                voice: voice,
                ui: pillUI,
                onSubmitCommand: { [weak self] q, lane in
                    self?.dispatchCommandAfterRestoringFocus(q, lane: lane)
                },
                onCancelVoiceOrDismiss: { [weak self] in
                    guard let self else { return }
                    self.voice.cancelListening()
                    self.pillUI.inputText = ""
                    self.hideCommandPill()
                },
                onOpenSettings: { [weak self] in
                    self?.hideCommandPill()
                    self?.openSettings()
                },
                onQuit: { NSApp.terminate(nil) }
            )
        )
        host.sizingOptions = [.intrinsicContentSize]
        panel.contentView = host
        self.pillPanel = panel
    }

    private func openOnboardingWindow() {
        if let existing = onboardingWindow, let vm = onboardingModel {
            vm.resetForReopen()
            vm.startTimers()
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let vm = OnboardingViewModel(
            initialStep: 1,
            staticSample: false,
            repoRoot: brain.resolveRepoRoot(),
            onCredentialsSaved: { [weak self] in
                self?.brain.restart()
            }
        )
        vm.onSkip = { [weak self] in
            self?.completeOnboarding()
        }
        self.onboardingModel = vm

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 520),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "Welcome to OxEarth"
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.isMovableByWindowBackground = true
        win.center()
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.contentView = NSHostingView(
            rootView: OnboardingView(model: vm) { [weak self] in
                self?.finishOnboarding()
            }
        )
        self.onboardingWindow = win
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Saves any edited model settings first; onboarding is only marked complete once the save succeeds.
    private func finishOnboarding() {
        guard let vm = onboardingModel else { return }
        if vm.hasPendingModelChanges {
            guard vm.saveModelSettings() else {
                vm.step = 2
                return
            }
        } else if !brain.llmConfigured {
            brain.restart()
        }
        completeOnboarding()
    }

    private func completeOnboarding() {
        UserDefaults.standard.set(true, forKey: "oxearth.onboarded.v2")
        onboardingModel?.stopTimers()
        onboardingWindow?.close()
        showCommandPill()
    }

    @objc private func togglePopover() {
        guard let btn = statusItem?.button, let pop = popover else { return }
        if pop.isShown {
            pop.performClose(nil)
        } else {
            rememberFrontmostApp()
            popoverUI.refreshPermissions()
            pop.show(relativeTo: btn.bounds, of: btn, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func toggleCommandPill() {
        guard let panel = pillPanel else { return }
        // Pressing the hotkey always interrupts a reply that is being read aloud.
        SpeechSynthesizer.shared.bargeInStop()
        if panel.isVisible {
            hideCommandPill()
        } else {
            showCommandPill()
        }
    }

    private func showCommandPill(preservePreviousApp: Bool = false) {
        guard let panel = pillPanel else { return }
        if !preservePreviousApp {
            rememberFrontmostApp()
        }
        panel.contentView?.layoutSubtreeIfNeeded()
        if let fitting = panel.contentView?.fittingSize {
            let h = max(128, min(420, fitting.height))
            panel.setContentSize(NSSize(width: 604, height: h))
        }
        if let screen = NSScreen.main {
            let x = screen.frame.midX - 302
            let y = screen.frame.maxY - panel.frame.height - 96
            panel.setFrameOrigin(NSPoint(x: x, y: y))
        }
        pillUI.startClock()
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Hides the pill, stops its orb clock, and cancels active dictation (while keeping "Hey Earth" wake standby intact!).
    private func hideCommandPill() {
        pillUI.stopClock()
        if voice.isListening {
            voice.cancelListening()
        }
        pillPanel?.orderOut(nil)
    }
}

@main
enum OxEarthMain {
    @MainActor
    static func main() {
        // Headless asset rendering mode (`OxEarthApp --render-assets <output-dir>`) exits in <2s
        // without starting the Brain subprocess, status bar item, or reading Keychain/UserDefaults.
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--render-assets") {
            let outDir = (idx + 1 < args.count) ? args[idx + 1] : "./build/shots"
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            let code = Shots.renderAll(to: outDir)
            exit(code)
        }

        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
