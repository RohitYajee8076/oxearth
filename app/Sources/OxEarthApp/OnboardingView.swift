import AppKit
import OxEarthClient
import OxEarthCore
import SwiftUI

public enum ModelProviderChoice: String, CaseIterable, Identifiable, Sendable {
    case openai = "OpenAI"
    case gemini = "Gemini"
    case claude = "Claude"
    case ollama = "Ollama"
    case gateway = "Gateway"

    public var id: String { rawValue }

    public var defaultBaseURL: String {
        switch self {
        case .openai: return "https://api.openai.com/v1"
        case .gemini: return "https://generativelanguage.googleapis.com/v1beta/openai"
        case .claude: return "https://api.anthropic.com/v1"
        case .ollama: return "http://127.0.0.1:11434/v1"
        case .gateway: return ""
        }
    }

    public var defaultModel: String {
        switch self {
        case .openai: return "gpt-4o-mini"
        case .gemini: return "gemini-2.5-flash"
        case .claude: return "claude-sonnet-4-5"
        case .ollama: return "llama3.2-vision"
        case .gateway: return ""
        }
    }

    /// Hint text shown in an empty field (the gateway has no built-in address, so it shows a neutral example).
    public var placeholderBaseURL: String {
        self == .gateway ? "https://your-gateway.example.com/v1" : defaultBaseURL
    }

    public var placeholderModel: String {
        self == .gateway ? "your-model-id" : defaultModel
    }

    public var badge: String {
        switch self {
        case .openai: return "Multimodal"
        case .gemini: return "Fast vision"
        case .claude: return "Computer use"
        case .ollama: return "100% local"
        case .gateway: return "Your proxy"
        }
    }
}

@MainActor
public final class OnboardingViewModel: ObservableObject {
    @Published public var step: Int = 1 // 1...6
    @Published public var selectedProvider: ModelProviderChoice = .openai
    @Published public var baseURL: String = ""
    @Published public var modelName: String = ""
    @Published public var apiKeyInput: String = ""
    @Published public var visionEnabled: Bool = true
    @Published public var detectedEnvSummary: String = ""
    @Published public var savedModelConfirmation: String = ""
    @Published public var savedModelIsError: Bool = false

    @Published public var axTrusted: Bool = false
    @Published public var screenRecording: Bool = false
    @Published public var micGranted: Bool = false
    @Published public var speechGranted: Bool = false

    @Published public var dryRunPrompt: String = "Open System Settings and preview Privacy & Security"
    @Published public var dryRunResult: String = ""
    @Published public var dryRunSteps: [OrbitStepSummary] = []
    @Published public var orbPhase: Double = 0.45

    public var onCredentialsSaved: (() -> Void)?
    /// When set, the guide shows a "Skip for now" button that dismisses setup without saving anything.
    public var onSkip: (() -> Void)?

    private var refreshTimer: Timer?
    private let isStaticSample: Bool
    private let repoRoot: URL?
    private var savedBaseURL: String = ""
    private var savedModelName: String = ""

    private static let keychainAccounts = ["LLM_API_KEY", "LLM_BASE_URL", "LLM_MODEL"]

    public init(
        initialStep: Int = 1,
        staticSample: Bool = false,
        repoRoot: URL? = nil,
        onCredentialsSaved: (() -> Void)? = nil
    ) {
        self.step = initialStep
        self.isStaticSample = staticSample
        self.repoRoot = repoRoot
        self.onCredentialsSaved = onCredentialsSaved
        if staticSample {
            self.selectedProvider = .openai
            self.baseURL = ModelProviderChoice.openai.defaultBaseURL
            self.modelName = ModelProviderChoice.openai.defaultModel
            self.detectedEnvSummary = "Detected in .env · gpt-4o-mini · Vision on"
            self.axTrusted = true
            self.screenRecording = true
            self.micGranted = true
            self.speechGranted = true
        } else {
            loadConfiguration()
            refreshPermissions()
        }
    }

    public func startTimers() {
        guard !isStaticSample, refreshTimer == nil else { return }
        let t = Timer(timeInterval: 1.0 / 24.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.orbPhase += 1.0 / 24.0
                if self.step == 4 && Int(self.orbPhase * 24) % 36 == 0 {
                    self.refreshPermissions()
                }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        refreshTimer = t
    }

    public func stopTimers() {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    /// Returns the guide to a clean first page (used every time the user re-opens it from the menu bar).
    public func resetForReopen() {
        step = 1
        dryRunSteps = []
        dryRunResult = ""
        savedModelConfirmation = ""
        savedModelIsError = false
        apiKeyInput = ""
        refreshPermissions()
    }

    public func selectProvider(_ provider: ModelProviderChoice) {
        selectedProvider = provider
        if baseURL.isEmpty || ModelProviderChoice.allCases.map(\.defaultBaseURL).contains(baseURL) {
            baseURL = provider.defaultBaseURL
        }
        if modelName.isEmpty || ModelProviderChoice.allCases.map(\.defaultModel).contains(modelName) {
            modelName = provider.defaultModel
        }
    }

    /// `true` when the Base URL, Model ID, or API key differs from what is currently stored/detected.
    public var hasPendingModelChanges: Bool {
        guard !isStaticSample else { return false }
        return baseURL.trimmingCharacters(in: .whitespacesAndNewlines) != savedBaseURL
            || modelName.trimmingCharacters(in: .whitespacesAndNewlines) != savedModelName
            || !apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @discardableResult
    public func saveModelSettings() -> Bool {
        guard !isStaticSample else { return true }
        let trimmedBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedKey = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !(trimmedBase.isEmpty && trimmedModel.isEmpty && trimmedKey.isEmpty) else {
            savedBaseURL = trimmedBase
            savedModelName = trimmedModel
            savedModelIsError = false
            savedModelConfirmation = "Nothing new to save."
            return true
        }

        var allOK = true
        if !trimmedBase.isEmpty {
            allOK = KeychainStore.save(account: "LLM_BASE_URL", value: trimmedBase) && allOK
        }
        if !trimmedModel.isEmpty {
            allOK = KeychainStore.save(account: "LLM_MODEL", value: trimmedModel) && allOK
        }
        if !trimmedKey.isEmpty {
            let keyOK = KeychainStore.save(account: "LLM_API_KEY", value: trimmedKey)
            allOK = keyOK && allOK
            if keyOK {
                apiKeyInput = ""
            }
        }

        if allOK {
            savedBaseURL = trimmedBase
            savedModelName = trimmedModel
            savedModelIsError = false
            savedModelConfirmation = "Saved securely in macOS Keychain · reloading…"
            onCredentialsSaved?()
        } else {
            savedModelIsError = true
            savedModelConfirmation = "Couldn't save to macOS Keychain — check Keychain access."
        }
        return allOK
    }

    /// Removes the saved Keychain overrides so OxEarth falls back to the `.env` file.
    public func clearKeychainOverrides() {
        guard !isStaticSample else { return }
        let allOK = Self.keychainAccounts
            .map { KeychainStore.delete(account: $0) }
            .allSatisfy { $0 }
        apiKeyInput = ""
        guard allOK else {
            savedModelIsError = true
            savedModelConfirmation = "Couldn't clear the Keychain — check Keychain access."
            return
        }
        loadConfiguration()
        savedModelIsError = false
        savedModelConfirmation = "Keychain overrides cleared · using .env · reloading…"
        onCredentialsSaved?()
    }

    public func refreshPermissions() {
        guard !isStaticSample else { return }
        axTrusted = AXInspector.isAccessibilityTrusted(prompt: false)
        screenRecording = ScreenCaptureEngine.hasScreenRecordingPermission()
        micGranted = VoiceEngine.hasMicrophonePermission()
        speechGranted = VoiceEngine.hasSpeechPermission()
    }

    public func runSafeDryRunTest(kind: String) {
        switch kind {
        case "profiles":
            let t0 = ProcessInfo.processInfo.systemUptime
            let profs = isStaticSample ? [] : AXInspector.discoverChromeProfiles()
            let ms1 = max(1, Int(((ProcessInfo.processInfo.systemUptime - t0) * 1000.0).rounded()))
            let found = !profs.isEmpty

            let t1 = ProcessInfo.processInfo.systemUptime
            let dryCheck = NativeExecutor.execute(
                command: "annotate",
                args: ["label": "Profile preview"],
                mode: .dryRun,
                snapshot: LiveSnapshot(
                    frontApp: "", bundleID: "", pid: 0, windowTitle: "", activeURL: "",
                    screenWidth: 1440, screenHeight: 900, elements: [], secureFieldHeld: false,
                    frameHash: "dry-run", elementRefs: [:]
                ),
                targetFrame: nil,
                expectedFrameHash: nil
            ) { _, _, _, _, _ in }
            let ms2 = max(1, Int(((ProcessInfo.processInfo.systemUptime - t1) * 1000.0).rounded()))

            let names = found ? profs.map(\.displayLabel).joined(separator: " · ") : "No Chrome profiles found"
            dryRunSteps = [
                OrbitStepSummary(
                    id: "d1",
                    label: found ? "Read Chrome profiles (\(profs.count) found)" : "Read Chrome profiles (none found)",
                    command: "discover_profiles",
                    status: found ? "verified" : "done",
                    elapsedMs: ms1,
                    verified: found
                ),
                OrbitStepSummary(
                    id: "d2",
                    label: "Zero clicks sent (Preview)",
                    command: "dry_run",
                    status: dryCheck.ok ? "done" : "failed",
                    elapsedMs: ms2,
                    verified: dryCheck.ok
                ),
            ]
            dryRunResult = names

        case "apps":
            let t0 = ProcessInfo.processInfo.systemUptime
            let safariURL: URL? = isStaticSample
                ? URL(fileURLWithPath: "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app")
                : NativeExecutor.resolveTrustedAppURL("Safari")
            let ms1 = max(1, Int(((ProcessInfo.processInfo.systemUptime - t0) * 1000.0).rounded()))

            let t1 = ProcessInfo.processInfo.systemUptime
            let settingsURL: URL? = isStaticSample
                ? URL(fileURLWithPath: "/System/Applications/System Settings.app")
                : NativeExecutor.resolveTrustedAppURL("System Settings")
            let ms2 = max(1, Int(((ProcessInfo.processInfo.systemUptime - t1) * 1000.0).rounded()))

            dryRunSteps = [
                OrbitStepSummary(
                    id: "d1",
                    label: safariURL != nil ? "Found Safari" : "Safari not found",
                    command: "resolve_app",
                    status: safariURL != nil ? "verified" : "failed",
                    elapsedMs: ms1,
                    verified: safariURL != nil
                ),
                OrbitStepSummary(
                    id: "d2",
                    label: settingsURL != nil ? "Found System Settings" : "System Settings not found",
                    command: "resolve_app",
                    status: settingsURL != nil ? "verified" : "failed",
                    elapsedMs: ms2,
                    verified: settingsURL != nil
                ),
            ]
            let sName = safariURL?.lastPathComponent ?? "Not found"
            let stName = settingsURL?.lastPathComponent ?? "Not found"
            dryRunResult = "Safari → \(sName) · Settings → \(stName)"

        default:
            let t0 = ProcessInfo.processInfo.systemUptime
            let privacy = isStaticSample ? PrivacyDecision.allowed : SecureFieldMask.evaluateSynchronously()
            let ms1 = max(1, Int(((ProcessInfo.processInfo.systemUptime - t0) * 1000.0).rounded()))

            let t1 = ProcessInfo.processInfo.systemUptime
            let dryCheck = NativeExecutor.execute(
                command: "annotate",
                args: ["label": "Preview"],
                mode: .dryRun,
                snapshot: LiveSnapshot(
                    frontApp: "", bundleID: "", pid: 0, windowTitle: "", activeURL: "",
                    screenWidth: 1440, screenHeight: 900, elements: [], secureFieldHeld: false,
                    frameHash: "dry-run", elementRefs: [:]
                ),
                targetFrame: nil,
                expectedFrameHash: nil
            ) { _, _, _, _, _ in }
            let ms2 = max(1, Int(((ProcessInfo.processInfo.systemUptime - t1) * 1000.0).rounded()))

            dryRunSteps = [
                OrbitStepSummary(
                    id: "d1",
                    label: privacy.blocked ? "Password Guard is holding the screen" : "Password Guard check passed",
                    command: "privacy_guard",
                    status: privacy.blocked ? "confirm" : "verified",
                    elapsedMs: ms1,
                    verified: !privacy.blocked
                ),
                OrbitStepSummary(
                    id: "d2",
                    label: "Preview target without clicking",
                    command: "dry_run",
                    status: dryCheck.ok ? "done" : "failed",
                    elapsedMs: ms2,
                    verified: dryCheck.ok
                ),
            ]
            dryRunResult = privacy.blocked
                ? "Password Guard is on: \(privacy.reason)"
                : "Preview check passed · Ready to work with your apps and browser."
        }
    }

    // MARK: - Configuration loading

    /// Loads Base URL / Model ID from Keychain overrides first, then `.env`, then the selected provider's defaults.
    private func loadConfiguration() {
        let root = repoRoot ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let raw = try? String(contentsOf: root.appendingPathComponent(".env"), encoding: .utf8)
        let env = raw.map(Self.parseDotEnv) ?? [:]

        let envBase = env["LLM_BASE_URL"] ?? ""
        let envModel = env["LLM_MODEL"] ?? ""
        let keychainBase = KeychainStore.load(account: "LLM_BASE_URL") ?? ""
        let keychainModel = KeychainStore.load(account: "LLM_MODEL") ?? ""
        let effectiveBase = keychainBase.isEmpty ? envBase : keychainBase

        selectedProvider = Self.inferProvider(baseURL: effectiveBase, providerHint: env["LLM_PROVIDER"] ?? "")
        baseURL = effectiveBase.isEmpty ? selectedProvider.defaultBaseURL : effectiveBase
        modelName = keychainModel.isEmpty
            ? (envModel.isEmpty ? selectedProvider.defaultModel : envModel)
            : keychainModel
        visionEnabled = Self.parseSupportsVision(env["LLM_SUPPORTS_VISION"])
        savedBaseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        savedModelName = modelName.trimmingCharacters(in: .whitespacesAndNewlines)

        if !envModel.isEmpty {
            detectedEnvSummary = "Auto-detected in .env · \(envModel) · Vision \(visionEnabled ? "on" : "off")"
        } else {
            detectedEnvSummary = ""
        }
    }

    static func parseDotEnv(_ raw: String) -> [String: String] {
        var parsed: [String: String] = [:]
        for line in raw.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            guard let eq = trimmed.firstIndex(of: "=") else { continue }
            let k = String(trimmed[..<eq]).trimmingCharacters(in: .whitespaces)
            var v = String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if (v.hasPrefix("\"") && v.hasSuffix("\"")) || (v.hasPrefix("'") && v.hasSuffix("'")) {
                v = String(v.dropFirst().dropLast())
            }
            parsed[k] = v
        }
        return parsed
    }

    static func inferProvider(baseURL: String, providerHint: String) -> ModelProviderChoice {
        let base = baseURL.lowercased()
        let hint = providerHint.lowercased()
        if base.isEmpty && hint.isEmpty { return .openai }
        if base.contains("11434") || hint == "ollama" { return .ollama }
        if base.contains("anthropic") || hint == "anthropic" || hint == "claude" { return .claude }
        if base.contains("googleapis") || hint == "gemini" { return .gemini }
        if base.isEmpty || base.contains("api.openai.com") { return .openai }
        return .gateway
    }

    /// Mirrors the Python `llm.py` rule: vision is on unless explicitly set to false / 0 / no / off.
    static func parseSupportsVision(_ raw: String?) -> Bool {
        let value = (raw ?? "true").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["false", "0", "no", "off"].contains(value)
    }
}

/// 6-Step Atmospheric Onboarding Wizard on the Signature Stratosphere Horizon Gradient (ZERO bare `@State`).
public struct OnboardingView: View {
    @ObservedObject public var model: OnboardingViewModel
    public let onFinish: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    private let stepLabels = ["Welcome", "Model", "Privacy", "Permissions", "Modes", "Try It"]

    private let neutralBackdrop: Bool

    public init(model: OnboardingViewModel, neutralBackdrop: Bool = false, onFinish: @escaping () -> Void) {
        self.model = model
        self.neutralBackdrop = neutralBackdrop
        self.onFinish = onFinish
    }

    public var body: some View {
        let p = OxTheme.palette(for: colorScheme)

        ZStack {
            if neutralBackdrop {
                p.surface
            } else {
                p.horizonGradient
                CartographicBackdropLines(color: p.inkPrimary.opacity(p.isDark ? 0.06 : 0.055))
            }

            VStack(spacing: 0) {
                topProgressRail(p)
                    .padding(.horizontal, 26)
                    .padding(.top, 20)
                    .padding(.bottom, 14)

                // Lifted Porcelain / Dusk content surface
                VStack(alignment: .leading, spacing: 0) {
                    stepContent(p)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                .padding(24)
                .background(
                    RoundedRectangle(cornerRadius: OxTheme.Radius.xl, style: .continuous)
                        .fill(neutralBackdrop ? p.lifted : p.surface.opacity(p.isDark ? 0.92 : 0.94))
                        .overlay(
                            RoundedRectangle(cornerRadius: OxTheme.Radius.xl, style: .continuous)
                                .stroke(p.hairline, lineWidth: 1)
                        )
                )
                .shadow(color: Color.black.opacity(neutralBackdrop ? 0.0 : (p.isDark ? 0.32 : 0.08)), radius: 22, y: 10)
                .padding(.horizontal, 24)

                bottomNavigationBar(p)
                    .padding(.horizontal, 28)
                    .padding(.vertical, 16)
            }
        }
        .frame(width: 680, height: 520)
        .onAppear { model.startTimers() }
        .onDisappear { model.stopTimers() }
    }

    // MARK: - Top 6-Step Progress Rail
    @ViewBuilder
    private func topProgressRail(_ p: OxTheme.Palette) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 7) {
                MeridianOrbView(state: .idle, size: 18, phase: model.orbPhase)
                    .frame(width: 22, height: 20)
                Text("OxEarth")
                    .font(OxTheme.Typography.headline)
                    .foregroundColor(p.inkPrimary)
            }

            Spacer()

            HStack(spacing: 6) {
                ForEach(1...6, id: \.self) { idx in
                    let isCurrent = model.step == idx
                    let isDone = idx < model.step
                    Button(action: { model.step = idx }) {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(isCurrent ? p.meridianEmerald : (isDone ? p.stratosphereSapphire : p.inkTertiary.opacity(0.35)))
                                .frame(width: 7, height: 7)
                            if isCurrent {
                                Text("\(idx). \(stepLabels[idx - 1])")
                                    .font(OxTheme.Typography.micro)
                                    .foregroundColor(p.inkPrimary)
                            }
                        }
                        .padding(.horizontal, isCurrent ? 9 : 5)
                        .padding(.vertical, 4)
                        .background(
                            Capsule()
                                .fill(isCurrent ? p.lifted : Color.clear)
                                .overlay(Capsule().stroke(isCurrent ? p.hairline : Color.clear, lineWidth: 1))
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - Step Router
    @ViewBuilder
    private func stepContent(_ p: OxTheme.Palette) -> some View {
        switch model.step {
        case 1: welcomeStep(p)
        case 2: modelPickerStep(p)
        case 3: privacyStep(p)
        case 4: permissionsStep(p)
        case 5: modesStep(p)
        default: tryLiveStep(p)
        }
    }

    // MARK: - Step 1: Welcome
    @ViewBuilder
    private func welcomeStep(_ p: OxTheme.Palette) -> some View {
        VStack(spacing: 16) {
            Spacer(minLength: 4)

            MeridianOrbView(state: .idle, size: 84, phase: model.orbPhase)
                .frame(width: 136, height: 120)

            VStack(spacing: 7) {
                Text("Talk, watch, or run in parallel.")
                    .font(OxTheme.Typography.display)
                    .foregroundColor(p.inkPrimary)
                    .multilineTextAlignment(.center)

                Text("OxEarth is a native macOS companion that moves across your apps and browser, watches pages quietly, and pauses before anything irreversible.")
                    .font(OxTheme.Typography.body)
                    .foregroundColor(p.inkSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 490)
            }

            HStack(spacing: 10) {
                featureChip(p, icon: "atom", title: "Parallel Tasks", subtitle: "Browser and Mac side by side", tint: p.stratosphereSapphire, wash: p.sapphireWash)
                featureChip(p, icon: "eye.fill", title: "Quiet Watches", subtitle: "Stays idle until things change", tint: p.solarGold, wash: p.goldWash)
                featureChip(p, icon: "lock.shield.fill", title: "Password Guard", subtitle: "Holds screen on private fields", tint: p.meridianEmerald, wash: p.emeraldWash)
            }
            .padding(.top, 4)

            Spacer(minLength: 4)
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func featureChip(_ p: OxTheme.Palette, icon: String, title: String, subtitle: String, tint: Color, wash: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(tint)
                .frame(width: 26, height: 26)
                .background(RoundedRectangle(cornerRadius: 8).fill(wash))
            Text(title)
                .font(OxTheme.Typography.subhead)
                .foregroundColor(p.inkPrimary)
            Text(subtitle)
                .font(OxTheme.Typography.caption)
                .foregroundColor(p.inkSecondary)
                .lineLimit(2)
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: OxTheme.Radius.md, style: .continuous)
                .fill(p.lifted)
                .overlay(RoundedRectangle(cornerRadius: OxTheme.Radius.md, style: .continuous).stroke(p.hairline, lineWidth: 1))
        )
    }

    // MARK: - Step 2: Pick a Model
    @ViewBuilder
    private func modelPickerStep(_ p: OxTheme.Palette) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Pick a Vision & Reasoning Model")
                    .font(OxTheme.Typography.title)
                    .foregroundColor(p.inkPrimary)
                Text("Works with OpenAI, Gemini, Claude, your own gateway, or local Ollama.")
                    .font(OxTheme.Typography.body)
                    .foregroundColor(p.inkSecondary)
            }

            if !model.detectedEnvSummary.isEmpty {
                HStack(spacing: 7) {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundColor(p.meridianEmerald)
                    Text(model.detectedEnvSummary)
                        .font(OxTheme.Typography.caption)
                        .foregroundColor(p.inkPrimary)
                    Spacer()
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: OxTheme.Radius.sm, style: .continuous)
                        .fill(p.emeraldWash)
                        .overlay(RoundedRectangle(cornerRadius: OxTheme.Radius.sm, style: .continuous).stroke(p.meridianEmerald.opacity(0.35), lineWidth: 1))
                )
            }

            // Interactive Provider Pills
            HStack(spacing: 7) {
                ForEach(ModelProviderChoice.allCases) { choice in
                    let sel = model.selectedProvider == choice
                    Button(action: { model.selectProvider(choice) }) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(choice.rawValue)
                                .font(OxTheme.Typography.caption)
                                .foregroundColor(sel ? p.onAccent : p.inkPrimary)
                            Text(choice.badge)
                                .font(OxTheme.Typography.micro)
                                .foregroundColor(sel ? p.onAccent.opacity(0.92) : p.inkTertiary)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: OxTheme.Radius.sm, style: .continuous)
                                .fill(sel ? p.buttonSapphire : p.lifted)
                                .overlay(
                                    RoundedRectangle(cornerRadius: OxTheme.Radius.sm, style: .continuous)
                                        .stroke(sel ? p.buttonSapphire : p.hairline, lineWidth: 1)
                                )
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            // Compact Endpoint + Model + Optional Keychain Override
            VStack(spacing: 8) {
                labeledField(p, label: "Base URL", placeholder: model.selectedProvider.placeholderBaseURL, text: $model.baseURL)
                labeledField(p, label: "Model ID", placeholder: model.selectedProvider.placeholderModel, text: $model.modelName)
                HStack(spacing: 10) {
                    Text("API Key")
                        .font(OxTheme.Typography.caption)
                        .foregroundColor(p.inkSecondary)
                        .frame(width: 72, alignment: .leading)
                    SecureField("Stored in Keychain (leave blank to use .env)", text: $model.apiKeyInput)
                        .textFieldStyle(.plain)
                        .font(OxTheme.Typography.mono)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: OxTheme.Radius.xs).fill(p.sunken))
                    Button("Save") { model.saveModelSettings() }
                        .font(OxTheme.Typography.caption)
                        .foregroundColor(p.onAccent)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: OxTheme.Radius.xs).fill(p.buttonEmerald))
                        .buttonStyle(.plain)
                }
                HStack(spacing: 10) {
                    Spacer().frame(width: 72)
                    Button(action: { model.clearKeychainOverrides() }) {
                        Text("Clear Keychain & use .env")
                            .font(OxTheme.Typography.caption)
                            .foregroundColor(p.inkPrimary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: OxTheme.Radius.xs)
                                    .fill(p.lifted)
                                    .overlay(RoundedRectangle(cornerRadius: OxTheme.Radius.xs).stroke(p.strongHairline, lineWidth: 1))
                            )
                    }
                    .buttonStyle(.plain)
                    .help("Remove the model settings saved in your Keychain and fall back to your .env file")
                    Spacer()
                }
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: OxTheme.Radius.md, style: .continuous)
                    .fill(p.lifted)
                    .overlay(RoundedRectangle(cornerRadius: OxTheme.Radius.md, style: .continuous).stroke(p.hairline, lineWidth: 1))
            )

            if !model.savedModelConfirmation.isEmpty {
                Text(model.savedModelConfirmation)
                    .font(OxTheme.Typography.caption)
                    .foregroundColor(model.savedModelIsError ? p.coralCutaway : p.meridianEmerald)
            }
        }
    }

    @ViewBuilder
    private func labeledField(_ p: OxTheme.Palette, label: String, placeholder: String, text: Binding<String>) -> some View {
        HStack(spacing: 10) {
            Text(label)
                .font(OxTheme.Typography.caption)
                .foregroundColor(p.inkSecondary)
                .frame(width: 72, alignment: .leading)
            TextField(placeholder, text: text)
                .textFieldStyle(.plain)
                .font(OxTheme.Typography.mono)
                .foregroundColor(p.inkPrimary)
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: OxTheme.Radius.xs).fill(p.sunken))
        }
    }

    // MARK: - Step 3: Privacy & Security
    @ViewBuilder
    private func privacyStep(_ p: OxTheme.Palette) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Your screen stays private")
                    .font(OxTheme.Typography.title)
                    .foregroundColor(p.inkPrimary)
                Text("Only the screen context your current task needs goes to the AI model you chose — never passwords, tokens, or idle desktop footage.")
                    .font(OxTheme.Typography.body)
                    .foregroundColor(p.inkSecondary)
            }

            // Signature Synchronous Password Blackout Card
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 26))
                    .foregroundColor(p.meridianEmerald)
                    .frame(width: 48, height: 48)
                    .background(RoundedRectangle(cornerRadius: 12).fill(p.emeraldWash))

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text("Password Guard")
                            .font(OxTheme.Typography.headline)
                            .foregroundColor(p.inkPrimary)
                        Text("ALWAYS ON")
                            .font(OxTheme.Typography.micro)
                            .foregroundColor(p.meridianEmerald)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(p.emeraldWash))
                    }
                    Text("Before every screen capture, OxEarth checks whether a password field is focused or secure input is on. If one is — or if it can't tell — the frame is held back and never sent anywhere.")
                        .font(OxTheme.Typography.caption)
                        .foregroundColor(p.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: OxTheme.Radius.md, style: .continuous)
                    .fill(p.lifted)
                    .overlay(RoundedRectangle(cornerRadius: OxTheme.Radius.md, style: .continuous).stroke(p.meridianEmerald.opacity(0.35), lineWidth: 1.2))
            )

            HStack(spacing: 10) {
                securityMiniCard(p, icon: "key.radiowaves.forward.fill", title: "Private local link", desc: "The app and the OxEarth engine talk only on your Mac, and each proves who it is before anything runs.")
                securityMiniCard(p, icon: "hand.raised.fill", title: "Approval before risky steps", desc: "Sends and deletes pause for your okay. A short delay stops accidental clicks, and Return is disabled.")
            }
        }
    }

    @ViewBuilder
    private func securityMiniCard(_ p: OxTheme.Palette, icon: String, title: String, desc: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(p.stratosphereSapphire)
                Text(title)
                    .font(OxTheme.Typography.subhead)
                    .foregroundColor(p.inkPrimary)
            }
            Text(desc)
                .font(OxTheme.Typography.caption)
                .foregroundColor(p.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: OxTheme.Radius.md, style: .continuous)
                .fill(p.lifted)
                .overlay(RoundedRectangle(cornerRadius: OxTheme.Radius.md, style: .continuous).stroke(p.hairline, lineWidth: 1))
        )
    }

    // MARK: - Step 4: macOS Permissions
    @ViewBuilder
    private func permissionsStep(_ p: OxTheme.Palette) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("macOS System Permissions")
                    .font(OxTheme.Typography.title)
                    .foregroundColor(p.inkPrimary)
                Text("Grant only what you use — you can review or revoke access in System Settings anytime.")
                    .font(OxTheme.Typography.body)
                    .foregroundColor(p.inkSecondary)
            }

            VStack(spacing: 10) {
                permissionCard(
                    p,
                    icon: "figure.walk.circle.fill",
                    title: "Accessibility",
                    detail: "Lets OxEarth read app controls, type cleanly, and detect password fields.",
                    granted: model.axTrusted
                ) {
                    _ = AXInspector.isAccessibilityTrusted(prompt: true)
                    if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                        NSWorkspace.shared.open(u)
                    }
                    model.refreshPermissions()
                }

                permissionCard(
                    p,
                    icon: "rectangle.dashed.badge.record",
                    title: "Screen Recording",
                    detail: "Lets OxEarth see what is on your screen so it knows where to click.",
                    granted: model.screenRecording
                ) {
                    _ = ScreenCaptureEngine.requestScreenRecordingPermission()
                    if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                        NSWorkspace.shared.open(u)
                    }
                    model.refreshPermissions()
                }

                permissionCard(
                    p,
                    icon: "mic.circle.fill",
                    title: "Microphone & On-Device Speech",
                    detail: "Optional hands-free voice commands processed on your Mac by default.",
                    granted: model.micGranted && model.speechGranted
                ) {
                    VoiceEngine.requestVoicePermissions { _ in
                        model.refreshPermissions()
                    }
                    let targetPane = !model.micGranted ? "Privacy_Microphone" : "Privacy_SpeechRecognition"
                    if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(targetPane)") {
                        NSWorkspace.shared.open(u)
                    }
                }
            }

            HStack(spacing: 10) {
                Image(systemName: "plus.circle.fill")
                    .font(.system(size: 14))
                    .foregroundColor(p.stratosphereSapphire)
                Text("Not listed in System Settings yet? Click “+” at the bottom of Accessibility or Screen Recording and pick Applications → OxEarth.app.")
                    .font(OxTheme.Typography.caption)
                    .foregroundColor(p.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                Button("Reveal App") {
                    NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                }
                .font(OxTheme.Typography.caption)
                .foregroundColor(p.stratosphereSapphire)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: OxTheme.Radius.xs + 2).fill(p.sapphireWash))
                .buttonStyle(.plain)
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: OxTheme.Radius.md, style: .continuous)
                    .fill(p.lifted)
                    .overlay(RoundedRectangle(cornerRadius: OxTheme.Radius.md, style: .continuous).stroke(p.hairline, lineWidth: 1))
            )
        }
    }

    @ViewBuilder
    private func permissionCard(
        _ p: OxTheme.Palette,
        icon: String,
        title: String,
        detail: String,
        granted: Bool,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 20))
                .foregroundColor(granted ? p.meridianEmerald : p.amberHold)
                .frame(width: 34)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(OxTheme.Typography.subhead)
                    .foregroundColor(p.inkPrimary)
                Text(detail)
                    .font(OxTheme.Typography.caption)
                    .foregroundColor(p.inkSecondary)
                    .lineLimit(2)
            }

            Spacer()

            if granted {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11))
                    Text("Granted")
                        .font(OxTheme.Typography.micro)
                }
                .foregroundColor(p.meridianEmerald)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(p.emeraldWash))
            } else {
                Button("Open Settings", action: action)
                    .font(OxTheme.Typography.caption)
                    .foregroundColor(p.onAccent)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: OxTheme.Radius.xs + 2).fill(p.buttonAmber))
                    .buttonStyle(.plain)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: OxTheme.Radius.md, style: .continuous)
                .fill(p.lifted)
                .overlay(RoundedRectangle(cornerRadius: OxTheme.Radius.md, style: .continuous).stroke(p.hairline, lineWidth: 1))
        )
    }

    // MARK: - Step 5: Four Modes & Parallel Tasks
    @ViewBuilder
    private func modesStep(_ p: OxTheme.Palette) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Four Modes + Parallel Tasks")
                    .font(OxTheme.Typography.title)
                    .foregroundColor(p.inkPrimary)
                Text("Choose how hands-on OxEarth should be — and switch modes anytime from the menu bar.")
                    .font(OxTheme.Typography.body)
                    .foregroundColor(p.inkSecondary)
            }

            HStack(spacing: 10) {
                modeTile(p, title: "Preview", badge: "Zero clicks", desc: "Shows what OxEarth would do without clicking or typing anything.", accent: p.inkSecondary)
                modeTile(p, title: "Background", badge: "Default", desc: "Works through Accessibility and your browser while your mouse stays free.", accent: p.meridianEmerald)
            }
            HStack(spacing: 10) {
                modeTile(p, title: "Drive", badge: "Esc×2 stops", desc: "Full desktop pointer & keyboard control with instant takeover pause.", accent: p.stratosphereSapphire)
                modeTile(p, title: "Guide", badge: "Ink overlay", desc: "Draws luminous circles, highlights, and arrows so you stay in control.", accent: p.solarGold)
            }

            HStack(spacing: 10) {
                Image(systemName: "atom")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(p.stratosphereSapphire)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Browser Tasks")
                        .font(OxTheme.Typography.subhead)
                        .foregroundColor(p.inkPrimary)
                    Text("Run several Chrome profile tasks at once in live browser tabs, without ever stealing your cursor.")
                        .font(OxTheme.Typography.caption)
                        .foregroundColor(p.inkSecondary)
                }
                Spacer()
            }
            .padding(11)
            .background(
                RoundedRectangle(cornerRadius: OxTheme.Radius.md, style: .continuous)
                    .fill(p.sapphireWash)
                    .overlay(RoundedRectangle(cornerRadius: OxTheme.Radius.md, style: .continuous).stroke(p.stratosphereSapphire.opacity(0.35), lineWidth: 1))
            )
        }
    }

    @ViewBuilder
    private func modeTile(_ p: OxTheme.Palette, title: String, badge: String, desc: String, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title)
                    .font(OxTheme.Typography.subhead)
                    .foregroundColor(p.inkPrimary)
                Spacer()
                Text(badge)
                    .font(OxTheme.Typography.micro)
                    .foregroundColor(accent)
            }
            Text(desc)
                .font(OxTheme.Typography.caption)
                .foregroundColor(p.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: OxTheme.Radius.md, style: .continuous)
                .fill(p.lifted)
                .overlay(RoundedRectangle(cornerRadius: OxTheme.Radius.md, style: .continuous).stroke(p.hairline, lineWidth: 1))
        )
    }

    // MARK: - Step 6: Try It (Safe Preview)
    @ViewBuilder
    private func tryLiveStep(_ p: OxTheme.Palette) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Try a Safe Preview Right Now")
                    .font(OxTheme.Typography.title)
                    .foregroundColor(p.inkPrimary)
                Text("Check app lookup, Chrome profiles, and the password-field check before you start.")
                    .font(OxTheme.Typography.body)
                    .foregroundColor(p.inkSecondary)
            }

            HStack(spacing: 8) {
                tryButton(p, label: "Check Password Guard", icon: "checkmark.shield.fill") {
                    model.runSafeDryRunTest(kind: "privacy")
                }
                tryButton(p, label: "Find Safari & Settings", icon: "app.badge.checkmark") {
                    model.runSafeDryRunTest(kind: "apps")
                }
                tryButton(p, label: "Find Chrome Profiles", icon: "person.2.fill") {
                    model.runSafeDryRunTest(kind: "profiles")
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                if model.dryRunSteps.isEmpty {
                    Text("Click any check above to run a real, zero-click test on this Mac.")
                        .font(OxTheme.Typography.caption)
                        .foregroundColor(p.inkTertiary)
                } else {
                    ForEach(model.dryRunSteps) { step in
                        let stLow = step.status.lowercased()
                        let iconName: String = (stLow == "failed" || stLow == "error")
                            ? "xmark.circle.fill"
                            : (stLow == "confirm" ? "lock.shield.fill" : "checkmark.seal.fill")
                        let iconColor: Color = (stLow == "failed" || stLow == "error")
                            ? p.coralCutaway
                            : (stLow == "confirm" ? p.amberHold : p.meridianEmerald)
                        HStack(spacing: 8) {
                            Image(systemName: iconName)
                                .font(.system(size: 11))
                                .foregroundColor(iconColor)
                            Text(step.label)
                                .font(OxTheme.Typography.caption)
                                .foregroundColor(p.inkPrimary)
                            Spacer()
                            Text(step.formattedClock)
                                .font(OxTheme.Typography.clock)
                                .foregroundColor(p.inkTertiary)
                        }
                    }
                    Divider().overlay(p.hairline)
                    Text(model.dryRunResult)
                        .font(OxTheme.Typography.mono)
                        .foregroundColor(p.meridianEmerald)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 118, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: OxTheme.Radius.md, style: .continuous)
                    .fill(p.lifted)
                    .overlay(RoundedRectangle(cornerRadius: OxTheme.Radius.md, style: .continuous).stroke(p.hairline, lineWidth: 1))
            )
        }
    }

    @ViewBuilder
    private func tryButton(_ p: OxTheme.Palette, label: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(p.meridianEmerald)
                Text(label)
                    .font(OxTheme.Typography.caption)
                    .foregroundColor(p.inkPrimary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: OxTheme.Radius.sm, style: .continuous)
                    .fill(p.lifted)
                    .overlay(RoundedRectangle(cornerRadius: OxTheme.Radius.sm, style: .continuous).stroke(p.strongHairline, lineWidth: 1))
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Bottom Bar
    @ViewBuilder
    private func bottomNavigationBar(_ p: OxTheme.Palette) -> some View {
        HStack {
            if model.step > 1 {
                Button(action: { model.step -= 1 }) {
                    Text("Back")
                        .font(OxTheme.Typography.subhead)
                        .foregroundColor(p.inkSecondary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: OxTheme.Radius.sm, style: .continuous)
                                .fill(p.surface.opacity(0.85))
                                .overlay(RoundedRectangle(cornerRadius: OxTheme.Radius.sm, style: .continuous).stroke(p.hairline, lineWidth: 1))
                        )
                }
                .buttonStyle(.plain)
            } else {
                Text("Step 1 of 6 · Open-source macOS companion")
                    .font(OxTheme.Typography.caption)
                    .foregroundColor(p.inkSecondary)
            }

            if model.step < 6, model.onSkip != nil {
                Button(action: { model.onSkip?() }) {
                    Text("Skip for now")
                        .font(OxTheme.Typography.caption)
                        .foregroundColor(p.inkSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.plain)
            }

            Spacer()

            if model.step < 6 {
                Button(action: { model.step += 1 }) {
                    HStack(spacing: 6) {
                        Text(model.step == 1 ? "Get Started" : "Continue")
                            .font(OxTheme.Typography.subhead)
                        Image(systemName: "arrow.right")
                            .font(.system(size: 11, weight: .bold))
                    }
                    .foregroundColor(p.onAccent)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: OxTheme.Radius.sm, style: .continuous)
                            .fill(p.buttonEmerald)
                    )
                }
                .buttonStyle(.plain)
            } else {
                Button(action: onFinish) {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 12))
                        Text("Finish & Launch OxEarth")
                            .font(OxTheme.Typography.subhead)
                    }
                    .foregroundColor(p.onAccent)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: OxTheme.Radius.sm, style: .continuous)
                            .fill(p.buttonEmerald)
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }
}

/// Subtle etched cartographic latitude/longitude arcs for the Stratosphere Horizon backdrop.
struct CartographicBackdropLines: View {
    let color: Color

    var body: some View {
        Canvas { ctx, size in
            let style = StrokeStyle(lineWidth: 1, dash: [4, 6])
            for i in 1...4 {
                let y = size.height * CGFloat(i) / 5.0
                var path = Path()
                path.move(to: CGPoint(x: 0, y: y))
                path.addQuadCurve(
                    to: CGPoint(x: size.width, y: y),
                    control: CGPoint(x: size.width * 0.5, y: y - 22)
                )
                ctx.stroke(path, with: .color(color), style: style)
            }
            for i in 1...5 {
                let x = size.width * CGFloat(i) / 6.0
                var path = Path()
                path.move(to: CGPoint(x: x, y: 0))
                path.addQuadCurve(
                    to: CGPoint(x: x, y: size.height),
                    control: CGPoint(x: x + (i <= 3 ? -26 : 26), y: size.height * 0.5)
                )
                ctx.stroke(path, with: .color(color), style: style)
            }
        }
        .allowsHitTesting(false)
    }
}
