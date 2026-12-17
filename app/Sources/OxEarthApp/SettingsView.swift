import AppKit
import OxEarthClient
import OxEarthCore
import SwiftUI

// MARK: - Private ~/.oxearth stores

enum PrivateStoreError: Error, LocalizedError {
    case unsafeDirectory
    case unsafeFile
    case tooLarge
    case invalid(String)
    case io(String)

    var errorDescription: String? {
        switch self {
        case .unsafeDirectory: return "~/.oxearth must be a folder only you can write to."
        case .unsafeFile: return "The file isn't a plain file owned by you."
        case .tooLarge: return "The file is too large."
        case .invalid(let reason): return reason
        case .io(let reason): return reason
        }
    }
}

/// Reads and writes owner-only (0600) files in `~/.oxearth`, replacing them atomically.
enum PrivateFileStore {
    static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".oxearth", isDirectory: true)
    }

    /// `nil` when the file does not exist yet.
    static func read(_ name: String, maxBytes: Int) throws -> Data? {
        let path = directory.appendingPathComponent(name).path
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw PrivateStoreError.io("Couldn't read \(name).")
        }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid() else { throw PrivateStoreError.unsafeFile }
        guard Int(info.st_size) <= maxBytes else { throw PrivateStoreError.tooLarge }
        guard let data = FileManager.default.contents(atPath: path) else { throw PrivateStoreError.io("Couldn't read \(name).") }
        return data
    }

    static func writeAtomically(_ data: Data, name: String) throws {
        let dir = directory.path
        var dirInfo = stat()
        if lstat(dir, &dirInfo) != 0 {
            guard errno == ENOENT, mkdir(dir, 0o700) == 0 else { throw PrivateStoreError.io("Couldn't create ~/.oxearth.") }
        } else {
            guard (dirInfo.st_mode & S_IFMT) == S_IFDIR, dirInfo.st_uid == getuid(), dirInfo.st_mode & 0o022 == 0 else {
                throw PrivateStoreError.unsafeDirectory
            }
        }
        let finalPath = dir + "/" + name
        var fileInfo = stat()
        if lstat(finalPath, &fileInfo) == 0, (fileInfo.st_mode & S_IFMT) != S_IFREG { throw PrivateStoreError.unsafeFile }

        let temp = dir + "/." + name + "." + OwnerProof.randomHex(bytes: 6)
        let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw PrivateStoreError.io("Couldn't write \(name).") }
        var finished = false
        defer { if !finished { unlink(temp) } }

        guard fchmod(fd, 0o600) == 0 else { close(fd); throw PrivateStoreError.io("Couldn't protect \(name).") }
        var offset = 0
        let wrote: Bool = data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            while offset < data.count {
                let n = write(fd, base + offset, data.count - offset)
                if n < 0 { if errno == EINTR { continue }; return false }
                offset += n
            }
            return true
        }
        guard wrote, fsync(fd) == 0 else { close(fd); throw PrivateStoreError.io("Couldn't write \(name).") }
        close(fd)
        guard rename(temp, finalPath) == 0 else { throw PrivateStoreError.io("Couldn't save \(name).") }
        finished = true
        let dirFD = open(dir, O_RDONLY)
        if dirFD >= 0 { fsync(dirFD); close(dirFD) }
    }
}

/// `~/.oxearth/egress_policy.json`: which hosts the Brain may send model requests to.
struct EgressPolicy: Equatable {
    var localOnly = false
    var allowedHosts: [String] = []
    /// Kept as-is so a hand-written per-role allowlist survives a save from this screen.
    var roleHosts: [String: [String]] = [:]
}

enum EgressPolicyStore {
    static let fileName = "egress_policy.json"
    static let maxBytes = 64 * 1024

    static func load() -> (policy: EgressPolicy, exists: Bool, problem: String?) {
        do {
            guard let data = try PrivateFileStore.read(fileName, maxBytes: maxBytes) else { return (EgressPolicy(), false, nil) }
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return (EgressPolicy(), true, "The saved egress policy isn't readable. Saving here replaces it.")
            }
            var policy = EgressPolicy()
            policy.localOnly = (object["local_only"] as? Bool) ?? false
            policy.allowedHosts = ((object["allowed_hosts"] as? [String]) ?? []).sorted()
            policy.roleHosts = (object["role_hosts"] as? [String: [String]]) ?? [:]
            return (policy, true, nil)
        } catch {
            return (EgressPolicy(), true, "The saved egress policy isn't readable. Saving here replaces it.")
        }
    }

    static func save(_ policy: EgressPolicy) throws {
        // Only the three keys the Brain knows; anything else would make it reject the whole file.
        let object: [String: Any] = [
            "local_only": policy.localOnly,
            "allowed_hosts": Array(Set(policy.allowedHosts)).sorted(),
            "role_hosts": policy.roleHosts.mapValues { Array(Set($0)).sorted() },
        ]
        var data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        data.append(0x0A)
        guard data.count <= maxBytes else { throw PrivateStoreError.tooLarge }
        try PrivateFileStore.writeAtomically(data, name: fileName)
    }

    /// Turns what the user typed (a host, a URL, `*.example.com`) into the canonical form the Brain accepts, or `nil`.
    static func normalizeHost(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !text.isEmpty, text.count <= 260 else { return nil }
        if let range = text.range(of: "://") { text = String(text[range.upperBound...]) }
        if let slash = text.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) { text = String(text[..<slash]) }
        if text.hasPrefix("[") || text.filter({ $0 == ":" }).count > 1 {
            return canonicalIP(text.trimmingCharacters(in: CharacterSet(charactersIn: "[]")))
        }
        if let colon = text.firstIndex(of: ":") { text = String(text[..<colon]) }
        if text.hasSuffix(".") { text.removeLast() }

        let wildcard = text.hasPrefix("*.")
        let host = wildcard ? String(text.dropFirst(2)) : text
        guard !host.isEmpty, host.allSatisfy({ $0.isASCII }) else { return nil }
        if let ip = canonicalIP(host) { return wildcard ? nil : ip }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        let validLabel: (String) -> Bool = { label in
            guard (1...63).contains(label.count), label.first != "-", label.last != "-" else { return false }
            return label.allSatisfy { $0.isLetter && $0.isASCII || $0.isNumber && $0.isASCII || $0 == "-" }
        }
        guard labels.allSatisfy(validLabel), let last = labels.last, !last.allSatisfy({ $0.isNumber }) else { return nil }
        if wildcard && labels.count < 2 { return nil }
        return wildcard ? "*." + host : host
    }

    private static func canonicalIP(_ text: String) -> String? {
        var v4 = in_addr()
        if inet_pton(AF_INET, text, &v4) == 1 {
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            return inet_ntop(AF_INET, &v4, &buffer, socklen_t(INET_ADDRSTRLEN)).map { String(cString: $0) }
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, text, &v6) == 1 {
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            return inet_ntop(AF_INET6, &v6, &buffer, socklen_t(INET6_ADDRSTRLEN)).map { String(cString: $0) }
        }
        return nil
    }

    static func isLoopback(_ host: String) -> Bool {
        let h = host.lowercased()
        return h == "localhost" || h == "127.0.0.1" || h == "::1" || h.hasPrefix("127.")
    }

    /// With no policy file the engine permits the configured HTTPS provider by default; once a file exists, only
    /// loopback and the allowlisted hosts are reachable.
    static func allows(host: String, in policy: EgressPolicy, fileExists: Bool = true) -> Bool {
        let h = host.lowercased()
        if isLoopback(h) { return true }
        if !fileExists { return true }
        if policy.localOnly { return false }
        return policy.allowedHosts.contains { pattern in
            pattern == h || (pattern.hasPrefix("*.") && h.hasSuffix(String(pattern.dropFirst(1))))
        }
    }
}

/// `~/.oxearth/app_notes.json`: private, user-written hints the planner sees for one app. Never shown to a model verbatim.
enum AppNotesStore {
    static let fileName = "app_notes.json"
    static let maxBytes = 256 * 1024
    static let maxNote = 2000
    static let maxKey = 160

    /// Same normalization as the Brain: compatibility-folded, lowercased, single spaces.
    static func normalizeKey(_ app: String) -> String? {
        let folded = app.precomposedStringWithCompatibilityMapping.lowercased()
        let key = folded.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !key.isEmpty, key.count <= maxKey, !key.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { return nil }
        return key
    }

    static func load() throws -> [String: String] {
        guard let data = try PrivateFileStore.read(fileName, maxBytes: maxBytes) else { return [:] }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PrivateStoreError.invalid("The app notes file isn't readable.")
        }
        var out: [String: String] = [:]
        for (key, value) in object {
            if let text = value as? String, let normalized = normalizeKey(key) { out[normalized] = text }
        }
        return out
    }

    static func save(_ notes: [String: String]) throws {
        let data = try JSONSerialization.data(withJSONObject: notes, options: [.sortedKeys])
        guard data.count <= maxBytes else { throw PrivateStoreError.tooLarge }
        try PrivateFileStore.writeAtomically(data, name: fileName)
    }
}

// MARK: - Providers

public enum LLMProviderChoice: String, CaseIterable, Identifiable, Sendable {
    case gemini, openai, anthropic, deepseek, openrouter, local, custom

    public var id: String { rawValue }

    var title: String {
        switch self {
        case .gemini: return "Google Gemini"
        case .openai: return "OpenAI"
        case .anthropic: return "Anthropic Claude"
        case .deepseek: return "DeepSeek"
        case .openrouter: return "OpenRouter"
        case .local: return "Ollama / LM Studio"
        case .custom: return "Custom OpenAI-Compatible"
        }
    }

    var badge: String {
        switch self {
        case .gemini: return "Fast vision"
        case .openai: return "Multimodal"
        case .anthropic: return "Computer use"
        case .deepseek: return "Low cost"
        case .openrouter: return "Many models"
        case .local: return "100% local"
        case .custom: return "Your server"
        }
    }

    /// The value the Brain reads from `LLM_PROVIDER`.
    var brainProvider: String {
        switch self {
        case .gemini: return "gemini"
        case .openai: return "openai"
        case .anthropic: return "anthropic"
        case .deepseek: return "deepseek"
        case .openrouter: return "openrouter"
        case .local: return "ollama"
        case .custom: return "compatible"
        }
    }

    var defaultBaseURL: String {
        switch self {
        case .gemini: return "https://generativelanguage.googleapis.com/v1beta"
        case .openai: return "https://api.openai.com/v1"
        case .anthropic: return "https://api.anthropic.com/v1"
        case .deepseek: return "https://api.deepseek.com/v1"
        case .openrouter: return "https://openrouter.ai/api/v1"
        case .local: return "http://127.0.0.1:11434/v1"
        case .custom: return ""
        }
    }

    var defaultModel: String {
        switch self {
        case .gemini: return "gemini-2.5-flash"
        case .openai: return "gpt-4o-mini"
        case .anthropic: return "claude-sonnet-4-5"
        case .deepseek: return "deepseek-chat"
        case .openrouter: return "openai/gpt-4o-mini"
        case .local: return "llama3.2-vision"
        case .custom: return ""
        }
    }

    var needsKey: Bool { self != .local }

    static func infer(baseURL: String, hint: String) -> LLMProviderChoice {
        switch hint.lowercased() {
        case "gemini": return .gemini
        case "openai": return .openai
        case "anthropic", "claude": return .anthropic
        case "deepseek": return .deepseek
        case "openrouter": return .openrouter
        case "ollama", "lmstudio", "vllm", "local": return .local
        case "compatible", "openai_compatible", "litellm": return .custom
        default: break
        }
        let base = baseURL.lowercased()
        if base.isEmpty || base.contains("api.openai.com") { return .openai }
        if base.contains("googleapis.com") { return .gemini }
        if base.contains("anthropic.com") { return .anthropic }
        if base.contains("deepseek.com") { return .deepseek }
        if base.contains("openrouter.ai") { return .openrouter }
        if base.contains("127.0.0.1") || base.contains("localhost") || base.contains(":11434") || base.contains(":1234") { return .local }
        return .custom
    }
}

// MARK: - View model

public enum SettingsTab: String, CaseIterable, Identifiable, Sendable {
    case general, voice, models, safety, shortcuts, privacy, about

    public var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "General"
        case .voice: return "Voice"
        case .models: return "Models & Providers"
        case .safety: return "Safety & Egress"
        case .shortcuts: return "Shortcuts"
        case .privacy: return "Privacy"
        case .about: return "About & Updates"
        }
    }

    var icon: String {
        switch self {
        case .general: return "slider.horizontal.3"
        case .voice: return "waveform"
        case .models: return "cpu"
        case .safety: return "lock.shield"
        case .shortcuts: return "command"
        case .privacy: return "eye.slash"
        case .about: return "info.circle"
        }
    }
}

enum UpdateState: Equatable {
    case idle
    case checking
    case upToDate
    case available(ReleaseManifest, URL)
    case downloading(String)
    case ready(URL)
    case failed(String)
}

struct PermissionRow: Identifiable, Equatable {
    let id: String
    let title: String
    let detail: String
    let granted: Bool
    let pane: String
}

struct RunningAppChoice: Identifiable, Equatable {
    let name: String
    let bundleID: String
    var id: String { bundleID }
}

@MainActor
public final class SettingsViewModel: ObservableObject {
    @Published var tab: SettingsTab = .general

    // General
    @Published private(set) var preferences = OverlayPreferences()
    @Published private(set) var showInDock: Bool = DockPresence.isEnabled

    // Voice
    @Published private(set) var sttModel: SttModelChoice = OxPreferences.sttModel
    @Published private(set) var spokenReplies: Bool = OxPreferences.spokenReplies
    @Published var needsEngineRestart = false

    // Models
    @Published var provider: LLMProviderChoice = .openai
    @Published var baseURL = ""
    @Published var modelName = ""
    @Published var apiKeyInput = ""
    @Published private(set) var hasSavedKey = false
    @Published private(set) var providerNotice = ""
    @Published private(set) var providerNoticeIsError = false
    @Published private(set) var egressIssue: String?
    @Published private(set) var egressIssueHost: String?

    // Safety
    @Published private(set) var driveConsent = OxPreferences.driveConsent
    @Published private(set) var egress = EgressPolicy()
    @Published private(set) var egressFileExists = false
    @Published private(set) var egressProblem: String?
    @Published var newEgressHost = ""
    @Published private(set) var egressNotice = ""

    // Privacy
    @Published private(set) var privateApps: [String] = []
    @Published var newPrivateApp = ""
    @Published private(set) var runningApps: [RunningAppChoice] = []
    @Published private(set) var hintKeys: [String] = []
    @Published var selectedHintApp: String?
    @Published var hintDraft = ""
    @Published var newHintApp = ""
    @Published private(set) var hintNotice = ""
    @Published private(set) var hintNoticeIsError = false
    @Published private(set) var permissions: [PermissionRow] = []

    // About
    @Published private(set) var update: UpdateState = .idle

    let brain: BrainBridge
    let voice: VoiceEngine
    let shortcuts: ShortcutSettingsModel

    private var hints: [String: String] = [:]
    private var loadedProvider: LLMProviderChoice = .openai
    /// The Base URL the engine is actually using (as last loaded or saved), not what is typed in the field.
    private var savedBaseURL = ""
    private var pollTimer: Timer?

    init(brain: BrainBridge, voice: VoiceEngine, shortcuts: ShortcutSettingsModel) {
        self.brain = brain
        self.voice = voice
        self.shortcuts = shortcuts
        reloadAll()
    }

    /// Re-reads every saved setting. Called when the window opens.
    func reloadAll() {
        preferences = OverlayPreferences.load()
        showInDock = DockPresence.isEnabled
        sttModel = OxPreferences.sttModel
        spokenReplies = OxPreferences.spokenReplies
        driveConsent = OxPreferences.driveConsent
        privateApps = OxPreferences.privateApps
        loadProviderConfiguration()
        reloadEgress()
        reloadHints()
        refreshRunningApps()
        refreshPermissions()
        voice.refreshInputDevices()
    }

    func startPolling() {
        guard pollTimer == nil else { return }
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshPermissions() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    // MARK: General

    /// Saves the choice and switches the Dock icon on or off right away.
    func setShowInDock(_ on: Bool) {
        showInDock = on
        DockPresence.isEnabled = on
        DockPresence.apply(on)
        // Changing the activation policy can drop focus; keep Settings in front.
        NSApp.activate(ignoringOtherApps: true)
    }

    func updatePreferences(_ change: (inout OverlayPreferences) -> Void) {
        var next = preferences
        change(&next)
        guard next != preferences else { return }
        preferences = next
        next.save()
        brain.reloadSettings()
    }

    // MARK: Voice

    func setSttModel(_ choice: SttModelChoice) {
        guard choice != sttModel else { return }
        sttModel = choice
        OxPreferences.sttModel = choice
        needsEngineRestart = true
    }

    func setSpokenReplies(_ on: Bool) {
        spokenReplies = on
        OxPreferences.spokenReplies = on
        if !on { SpeechSynthesizer.shared.bargeInStop() }
    }

    func testVoice() {
        SpeechSynthesizer.shared.bargeInStop()
        SpeechSynthesizer.shared.speak("Hi, I'm OxEarth. This is how I'll read answers out loud.")
    }

    func stopVoiceTest() {
        SpeechSynthesizer.shared.bargeInStop()
    }

    func restartEngine() {
        needsEngineRestart = false
        brain.reloadSettings(restartEngine: true)
    }

    // MARK: Models & providers

    private func loadProviderConfiguration() {
        let env = (try? String(contentsOf: brain.resolveRepoRoot().appendingPathComponent(".env"), encoding: .utf8))
            .map(OnboardingViewModel.parseDotEnv) ?? [:]
        let keychainBase = KeychainStore.load(account: "LLM_BASE_URL") ?? ""
        let base = keychainBase.isEmpty ? (env["LLM_BASE_URL"] ?? "") : keychainBase
        let savedProvider = KeychainStore.load(account: OxPreferences.llmProviderAccount) ?? ""
        let savedFor = KeychainStore.load(account: OxPreferences.llmProviderBaseURLAccount) ?? ""
        let hint = (!savedProvider.isEmpty && savedFor == keychainBase) ? savedProvider : (env["LLM_PROVIDER"] ?? "")
        let inferred = LLMProviderChoice.infer(baseURL: base, hint: hint)
        loadedProvider = inferred
        provider = inferred
        baseURL = base.isEmpty ? inferred.defaultBaseURL : base
        savedBaseURL = baseURL
        let keychainModel = KeychainStore.load(account: "LLM_MODEL") ?? ""
        let envModel = env["LLM_MODEL"] ?? ""
        modelName = !keychainModel.isEmpty ? keychainModel : (!envModel.isEmpty ? envModel : inferred.defaultModel)
        apiKeyInput = ""
        refreshSavedKeyFlag()
        refreshEgressIssue()
    }

    private func refreshSavedKeyFlag() {
        let perProvider = KeychainStore.load(account: OxPreferences.apiKeyAccount(forProvider: provider.rawValue)) ?? ""
        let active = KeychainStore.load(account: "LLM_API_KEY") ?? ""
        hasSavedKey = !perProvider.isEmpty || (provider == loadedProvider && !active.isEmpty)
    }

    func selectProvider(_ choice: LLMProviderChoice) {
        let oldDefaults = [provider.defaultBaseURL, ""]
        let oldModels = [provider.defaultModel, ""]
        provider = choice
        if oldDefaults.contains(baseURL) || LLMProviderChoice.allCases.map(\.defaultBaseURL).contains(baseURL) {
            baseURL = choice.defaultBaseURL
        }
        if oldModels.contains(modelName) || LLMProviderChoice.allCases.map(\.defaultModel).contains(modelName) {
            modelName = choice.defaultModel
        }
        apiKeyInput = ""
        providerNotice = ""
        refreshSavedKeyFlag()
        refreshEgressIssue()
    }

    func useProviderDefaults() {
        baseURL = provider.defaultBaseURL
        modelName = provider.defaultModel
    }

    func useLocalServer(port: Int) {
        baseURL = "http://127.0.0.1:\(port)/v1"
    }

    private func providerURLError(_ raw: String) -> String? {
        guard let components = URLComponents(string: raw), let scheme = components.scheme?.lowercased(),
              let host = components.host, !host.isEmpty, ["http", "https"].contains(scheme),
              !raw.contains(where: { $0.isWhitespace }) else {
            return "Enter a full address such as https://api.example.com/v1."
        }
        if scheme == "http" && !EgressPolicyStore.isLoopback(host) {
            return "Remote servers must use https://. Plain http:// is only allowed on this Mac."
        }
        return nil
    }

    func saveProvider() {
        var base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        var model = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty { base = provider.defaultBaseURL }
        if model.isEmpty { model = provider.defaultModel }
        // Gemini's own API lives at /v1beta; the compatibility path belongs to the OpenAI-style provider.
        if provider == .gemini, base.contains("/openai") { base = provider.defaultBaseURL }
        if let problem = providerURLError(base) {
            providerNoticeIsError = true
            providerNotice = problem
            return
        }
        guard !model.isEmpty else {
            providerNoticeIsError = true
            providerNotice = "Enter the model name to use."
            return
        }

        let keyAccount = OxPreferences.apiKeyAccount(forProvider: provider.rawValue)
        var ok = KeychainStore.save(account: "LLM_BASE_URL", value: base)
        ok = KeychainStore.save(account: "LLM_MODEL", value: model) && ok
        ok = KeychainStore.save(account: OxPreferences.llmProviderAccount, value: provider.brainProvider) && ok
        ok = KeychainStore.save(account: OxPreferences.llmProviderBaseURLAccount, value: base) && ok
        if !key.isEmpty {
            ok = KeychainStore.save(account: keyAccount, value: key) && ok
            ok = KeychainStore.save(account: "LLM_API_KEY", value: key) && ok
        } else if let remembered = KeychainStore.load(account: keyAccount), !remembered.isEmpty {
            ok = KeychainStore.save(account: "LLM_API_KEY", value: remembered) && ok
        } else if provider != loadedProvider || provider == .local {
            // Never send the previous provider's key to a different company.
            ok = KeychainStore.delete(account: "LLM_API_KEY") && ok
        }
        guard ok else {
            providerNoticeIsError = true
            providerNotice = "Couldn't save to the macOS Keychain. Check Keychain access and try again."
            return
        }

        baseURL = base
        savedBaseURL = base
        modelName = model
        apiKeyInput = ""
        loadedProvider = provider
        refreshSavedKeyFlag()
        providerNoticeIsError = false
        providerNotice = "Saved in the Keychain. Switching to \(provider.title)…"
        brain.reloadSettings(restartEngine: true)
        refreshEgressIssue()
    }

    func clearProviderKey() {
        _ = KeychainStore.delete(account: OxPreferences.apiKeyAccount(forProvider: provider.rawValue))
        if provider == loadedProvider { _ = KeychainStore.delete(account: "LLM_API_KEY") }
        apiKeyInput = ""
        refreshSavedKeyFlag()
        providerNoticeIsError = false
        providerNotice = "Removed the saved key. Restart the engine to apply."
        needsEngineRestart = true
    }

    private func refreshEgressIssue() {
        let host = URLComponents(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines))?.host?.lowercased() ?? ""
        egressIssue = nil
        egressIssueHost = nil
        guard !host.isEmpty, !EgressPolicyStore.isLoopback(host) else { return }
        if egressFileExists && egress.localOnly {
            egressIssue = "Local-only is on, so \(host) is blocked. Turn it off in Safety & Egress to use \(provider.title)."
        } else if !EgressPolicyStore.allows(host: host, in: egress, fileExists: egressFileExists) {
            egressIssue = "\(host) isn't on your egress allowlist yet, so the engine will refuse to call it."
            egressIssueHost = host
        }
    }

    func allowProviderHost() {
        guard let host = egressIssueHost else { return }
        addEgressHost(host)
        refreshEgressIssue()
    }

    // MARK: Safety & egress

    func setDriveConsent(_ on: Bool) {
        driveConsent = on
        OxPreferences.driveConsent = on
        brain.reloadSettings()
    }

    func reloadEgress() {
        let loaded = EgressPolicyStore.load()
        egress = loaded.policy
        egressFileExists = loaded.exists
        egressProblem = loaded.problem
        refreshEgressIssue()
    }

    private func saveEgress(_ policy: EgressPolicy, notice: String) {
        var next = policy
        var message = notice
        // Creating the policy switches the engine from "allow my provider" to "allow only the list", so the provider
        // that works today is added first. Otherwise the first click here would cut it off.
        if !egressFileExists,
           let host = URLComponents(string: savedBaseURL)?.host?.lowercased(),
           !host.isEmpty, !EgressPolicyStore.isLoopback(host), !next.allowedHosts.contains(host) {
            next.allowedHosts.append(host)
            next.allowedHosts.sort()
            message += " Also allowed \(host), your current provider, so it keeps working."
        }
        do {
            try EgressPolicyStore.save(next)
            egress = next
            egressFileExists = true
            egressProblem = nil
            egressNotice = message
            needsEngineRestart = true
        } catch {
            egressNotice = error.localizedDescription
        }
        refreshEgressIssue()
    }

    func setLocalOnly(_ on: Bool) {
        var policy = egress
        policy.localOnly = on
        saveEgress(policy, notice: on ? "Local-only is on. Only this Mac can be reached." : "Local-only is off.")
    }

    func addEgressHost(_ raw: String? = nil) {
        let typed = raw ?? newEgressHost
        guard let host = EgressPolicyStore.normalizeHost(typed) else {
            egressNotice = "That isn't a valid host. Use a name like api.openai.com or *.example.com."
            return
        }
        var policy = egress
        if !policy.allowedHosts.contains(host) { policy.allowedHosts.append(host) }
        policy.allowedHosts.sort()
        newEgressHost = ""
        saveEgress(policy, notice: "Allowed \(host).")
    }

    func removeEgressHost(_ host: String) {
        var policy = egress
        policy.allowedHosts.removeAll { $0 == host }
        saveEgress(policy, notice: "Removed \(host).")
    }

    // MARK: Privacy

    private func savePrivateApps(_ list: [String]) {
        privateApps = list
        OxPreferences.privateApps = list
    }

    func addPrivateApp(_ raw: String? = nil) {
        let value = (raw ?? newPrivateApp).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 160 else { return }
        if !privateApps.contains(where: { $0.caseInsensitiveCompare(value) == .orderedSame }) {
            savePrivateApps(privateApps + [value])
        }
        newPrivateApp = ""
    }

    func removePrivateApp(_ value: String) {
        savePrivateApps(privateApps.filter { $0 != value })
    }

    func refreshRunningApps() {
        let own = Bundle.main.bundleIdentifier
        runningApps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != own }
            .compactMap { app -> RunningAppChoice? in
                guard let id = app.bundleIdentifier, let name = app.localizedName else { return nil }
                return RunningAppChoice(name: name, bundleID: id)
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func reloadHints() {
        do {
            hints = try AppNotesStore.load()
            hintKeys = hints.keys.sorted()
            hintNotice = ""
            hintNoticeIsError = false
        } catch {
            hints = [:]
            hintKeys = []
            hintNotice = error.localizedDescription
            hintNoticeIsError = true
        }
        if let selected = selectedHintApp, hints[selected] == nil { selectedHintApp = nil }
    }

    func selectHintApp(_ key: String?) {
        selectedHintApp = key
        hintDraft = key.flatMap { hints[$0] } ?? ""
        hintNotice = ""
    }

    func addHintApp(_ raw: String? = nil) {
        let typed = raw ?? newHintApp
        guard let key = AppNotesStore.normalizeKey(typed) else {
            hintNoticeIsError = true
            hintNotice = "Enter an app name (up to \(AppNotesStore.maxKey) characters)."
            return
        }
        if hints[key] == nil {
            hints[key] = ""
            hintKeys = hints.keys.sorted()
        }
        newHintApp = ""
        selectHintApp(key)
    }

    func saveHint() {
        guard let key = selectedHintApp else { return }
        let text = hintDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count <= AppNotesStore.maxNote else {
            hintNoticeIsError = true
            hintNotice = "Keep the hint under \(AppNotesStore.maxNote) characters."
            return
        }
        var next = hints
        if text.isEmpty { next.removeValue(forKey: key) } else { next[key] = text }
        do {
            try AppNotesStore.save(next)
            hints = next
            hintKeys = hints.keys.sorted()
            hintNoticeIsError = false
            hintNotice = text.isEmpty ? "Removed." : "Saved privately (owner-only file)."
            if text.isEmpty { selectedHintApp = nil; hintDraft = "" }
        } catch {
            hintNoticeIsError = true
            hintNotice = error.localizedDescription
        }
    }

    func deleteHint(_ key: String) {
        var next = hints
        next.removeValue(forKey: key)
        do {
            try AppNotesStore.save(next)
            hints = next
            hintKeys = hints.keys.sorted()
            if selectedHintApp == key { selectedHintApp = nil; hintDraft = "" }
            hintNoticeIsError = false
            hintNotice = "Removed."
        } catch {
            hintNoticeIsError = true
            hintNotice = error.localizedDescription
        }
    }

    func refreshPermissions() {
        permissions = [
            PermissionRow(id: "ax", title: "Accessibility", detail: "Click, type and check results",
                          granted: AXInspector.isAccessibilityTrusted(prompt: false), pane: "Privacy_Accessibility"),
            PermissionRow(id: "screen", title: "Screen Recording", detail: "See your screen",
                          granted: ScreenCaptureEngine.hasScreenRecordingPermission(), pane: "Privacy_ScreenCapture"),
            PermissionRow(id: "mic", title: "Microphone", detail: "Voice commands",
                          granted: VoiceEngine.hasMicrophonePermission(), pane: "Privacy_Microphone"),
            PermissionRow(id: "speech", title: "Speech Recognition", detail: "On-device transcription",
                          granted: VoiceEngine.hasSpeechPermission(), pane: "Privacy_SpeechRecognition"),
            PermissionRow(id: "input", title: "Input Monitoring", detail: "Push-to-Talk and Esc × 2",
                          granted: GlobalHotkeyAndKillSwitch.hasInputMonitoringAccess, pane: "Privacy_ListenEvent"),
        ]
    }

    func openPrivacyPane(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: About & updates

    static let defaultFeedURL = "https://github.com/RohitYajee8076/oxearth/releases/latest/download/oxearth-update.json"

    func openDoc(_ name: String) {
        let url = brain.resolveRepoRoot().appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.open(url)
        }
    }

    func docExists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: brain.resolveRepoRoot().appendingPathComponent(name).path)
    }

    func openDataFolder() {
        NSWorkspace.shared.open(PrivateFileStore.directory)
    }

    func checkForUpdates() {
        if case .checking = update { return }
        update = .checking
        Task { await runUpdateCheck() }
    }

    private func runUpdateCheck() async {
        guard let keyText = Bundle.main.object(forInfoDictionaryKey: "OxEarthUpdatePublicKey") as? String,
              let key = try? UpdateCheck.publicKey(base64: keyText) else {
            update = .failed("Updates aren't set up in this build: it has no signing key, so nothing can be verified.")
            return
        }
        let feed = (Bundle.main.object(forInfoDictionaryKey: "OxEarthUpdateFeedURL") as? String) ?? Self.defaultFeedURL
        do {
            let feedURL = try UpdateCheck.validatedDownloadURL(feed)
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 15
            let session = URLSession(configuration: configuration)
            let (data, response) = try await session.data(from: feedURL)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url?.scheme?.lowercased() == "https" else {
                update = .failed("The update server didn't answer. Try again later.")
                return
            }
            let manifest = try UpdateCheck.decodeManifest(data)
            do {
                let url = try UpdateCheck.verify(manifest, currentVersion: UpdateCheck.appVersion, publicKey: key)
                update = .available(manifest, url)
            } catch UpdateCheckError.notNewer {
                update = .upToDate
            }
        } catch let error as UpdateCheckError {
            update = .failed(error.localizedDescription)
        } catch {
            update = .failed("Couldn't reach the update server.")
        }
    }

    func downloadUpdate() {
        guard case .available(let manifest, let url) = update else { return }
        update = .downloading("Downloading \(manifest.version)…")
        Task { await runDownload(manifest: manifest, url: url) }
    }

    private func runDownload(manifest: ReleaseManifest, url: URL) async {
        do {
            let (tempFile, response) = try await URLSession.shared.download(from: url)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url?.scheme?.lowercased() == "https" else {
                update = .failed("The download failed. Try again later.")
                return
            }
            update = .downloading("Verifying checksum…")
            let digest = try UpdateCheck.sha256Hex(ofFileAt: tempFile)
            try UpdateCheck.verifySHA256(actualHex: digest, expectedHex: manifest.sha256)

            let allowed = ["dmg", "zip", "pkg"]
            let ext = allowed.contains(url.pathExtension.lowercased()) ? url.pathExtension.lowercased() : "dmg"
            let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
            var destination = downloads.appendingPathComponent("OxEarth-\(manifest.version).\(ext)")
            var counter = 2
            while FileManager.default.fileExists(atPath: destination.path) {
                destination = downloads.appendingPathComponent("OxEarth-\(manifest.version)-\(counter).\(ext)")
                counter += 1
            }
            try FileManager.default.moveItem(at: tempFile, to: destination)
            update = .ready(destination)
            NSWorkspace.shared.activateFileViewerSelecting([destination])
        } catch let error as UpdateCheckError {
            update = .failed(error.localizedDescription)
        } catch {
            update = .failed("The download failed. Try again later.")
        }
    }
}

// MARK: - Shared Atlas building blocks

private enum AtlasFont {
    static let pageTitle = Font.system(size: 24, weight: .semibold, design: .serif)
    static let cardTitle = Font.system(size: 11, weight: .bold, design: .monospaced)
    static let rowTitle = Font.system(size: 13.5, weight: .semibold)
    static let rowDetail = Font.system(size: 11.5, weight: .regular)
}

struct AtlasCard<Content: View>: View {
    let palette: OxAtlas.Palette
    let title: String?
    let content: Content

    init(_ palette: OxAtlas.Palette, title: String? = nil, @ViewBuilder content: () -> Content) {
        self.palette = palette
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title {
                Text(title.uppercased())
                    .font(AtlasFont.cardTitle)
                    .tracking(1.2)
                    .foregroundColor(palette.inkTertiary)
            }
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(palette.raised)
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(palette.hairline, lineWidth: 1))
        )
    }
}

struct AtlasRow<Control: View>: View {
    let palette: OxAtlas.Palette
    let title: String
    let detail: String?
    let control: Control

    init(_ palette: OxAtlas.Palette, title: String, detail: String? = nil, @ViewBuilder control: () -> Control) {
        self.palette = palette
        self.title = title
        self.detail = detail
        self.control = control()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(AtlasFont.rowTitle)
                    .foregroundColor(palette.ink)
                if let detail {
                    Text(detail)
                        .font(AtlasFont.rowDetail)
                        .foregroundColor(palette.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 10)
            control
        }
    }
}

struct AtlasSwitch: View {
    let palette: OxAtlas.Palette
    let isOn: Bool
    let label: String
    let onChange: (Bool) -> Void

    var body: some View {
        Toggle(label, isOn: Binding(get: { isOn }, set: onChange))
            .labelsHidden()
            .toggleStyle(.switch)
            .tint(palette.emerald)
    }
}

struct AtlasSegmented<Option: Hashable>: View {
    let palette: OxAtlas.Palette
    let options: [Option]
    let selected: Option
    let title: (Option) -> String
    let onSelect: (Option) -> Void

    var body: some View {
        HStack(spacing: 3) {
            ForEach(options, id: \.self) { option in
                let isSelected = option == selected
                Button(action: { onSelect(option) }) {
                    Text(title(option))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(isSelected ? palette.onAccent : palette.inkSecondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(isSelected ? palette.buttonEmerald : Color.clear)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(palette.sunken)
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(palette.hairline, lineWidth: 1))
        )
    }
}

struct AtlasButton: View {
    enum Style { case primary, secondary, danger }

    let palette: OxAtlas.Palette
    let title: String
    var style: Style = .secondary
    var icon: String?
    var disabled = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let icon { Image(systemName: icon).font(.system(size: 11, weight: .semibold)) }
                Text(title).font(.system(size: 12, weight: .semibold))
            }
            .foregroundColor(disabled ? palette.inkTertiary : foreground)
            .padding(.horizontal, 13)
            .padding(.vertical, 7)
            .background(Capsule().fill(disabled ? palette.sunken : fill))
            .overlay(Capsule().strokeBorder(stroke, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    private var foreground: Color {
        switch style {
        case .primary: return palette.onAccent
        case .secondary: return palette.ink
        case .danger: return palette.coral
        }
    }

    private var fill: Color {
        switch style {
        case .primary: return palette.buttonEmerald
        case .secondary: return palette.sunken
        case .danger: return palette.coralWash
        }
    }

    private var stroke: Color {
        switch style {
        case .primary: return Color.clear
        case .secondary: return palette.strongHairline
        case .danger: return palette.coral.opacity(0.4)
        }
    }
}

struct AtlasField: View {
    let palette: OxAtlas.Palette
    let placeholder: String
    @Binding var text: String
    var secure = false
    var mono = false

    var body: some View {
        Group {
            if secure {
                SecureField(placeholder, text: $text)
            } else {
                TextField(placeholder, text: $text)
            }
        }
        .textFieldStyle(.plain)
        .font(mono ? OxTheme.Typography.mono : .system(size: 12.5))
        .foregroundColor(palette.ink)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(palette.sunken)
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(palette.strongHairline, lineWidth: 1))
        )
    }
}

struct AtlasNotice: View {
    let palette: OxAtlas.Palette
    let text: String
    var isError = false
    var icon: String?

    var body: some View {
        if !text.isEmpty {
            Label(text, systemImage: icon ?? (isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"))
                .font(AtlasFont.rowDetail)
                .foregroundColor(isError ? palette.coral : palette.emerald)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Settings window

public struct SettingsView: View {
    @ObservedObject var model: SettingsViewModel
    @ObservedObject var voice: VoiceEngine
    @ObservedObject var brain: BrainBridge
    @ObservedObject var shortcuts: ShortcutSettingsModel
    @Environment(\.colorScheme) private var colorScheme

    public init(model: SettingsViewModel, voice: VoiceEngine, brain: BrainBridge, shortcuts: ShortcutSettingsModel) {
        self.model = model
        self.voice = voice
        self.brain = brain
        self.shortcuts = shortcuts
    }

    public var body: some View {
        let p = OxAtlas.palette(for: colorScheme)
        HStack(spacing: 0) {
            sidebar(p)
            Rectangle().fill(p.hairline).frame(width: 1)
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text(model.tab.title)
                            .font(AtlasFont.pageTitle)
                            .foregroundColor(p.ink)
                        tabContent(p)
                    }
                    .padding(26)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if model.needsEngineRestart {
                    restartBar(p)
                }
            }
        }
        .frame(width: 840, height: 620)
        .background(p.paper)
    }

    private func sidebar(_ p: OxAtlas.Palette) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: "globe.americas.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(p.emerald)
                Text("OxEarth")
                    .font(.system(size: 15, weight: .semibold, design: .serif))
                    .foregroundColor(p.ink)
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 14)
            .padding(.top, 6)

            ForEach(SettingsTab.allCases) { tab in
                let selected = model.tab == tab
                Button(action: { model.tab = tab }) {
                    HStack(spacing: 9) {
                        Image(systemName: tab.icon)
                            .font(.system(size: 12.5, weight: .semibold))
                            .frame(width: 18)
                        Text(tab.title)
                            .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                        Spacer(minLength: 0)
                    }
                    .foregroundColor(selected ? p.emerald : p.inkSecondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(selected ? p.emeraldWash : Color.clear)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            Spacer()
        }
        .padding(12)
        .frame(width: 200)
        .frame(maxHeight: .infinity)
        .background(p.sunken)
    }

    private func restartBar(_ p: OxAtlas.Palette) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .foregroundColor(p.amber)
            Text("Restart the engine to apply your changes.")
                .font(OxTheme.Typography.caption)
                .foregroundColor(p.ink)
            Spacer()
            AtlasButton(palette: p, title: "Restart engine", style: .primary, action: { model.restartEngine() })
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(p.amberWash)
    }

    @ViewBuilder
    private func tabContent(_ p: OxAtlas.Palette) -> some View {
        switch model.tab {
        case .general: GeneralTab(model: model)
        case .voice: VoiceTab(model: model, voice: voice)
        case .models: ModelsTab(model: model)
        case .safety: SafetyTab(model: model)
        case .shortcuts: ShortcutsTab(shortcuts: shortcuts)
        case .privacy: PrivacyTab(model: model)
        case .about: AboutTab(model: model)
        }
    }
}

// MARK: - Tab 1: General

private struct GeneralTab: View {
    @ObservedObject var model: SettingsViewModel
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let p = OxAtlas.palette(for: colorScheme)
        AtlasCard(p, title: "Companion") {
            AtlasRow(p, title: "Show Meridian Orb", detail: "The glowing orb that flies to what OxEarth is working on.") {
                AtlasSwitch(palette: p, isOn: model.preferences.showOrb, label: "Show Meridian Orb") { on in
                    model.updatePreferences { $0.showOrb = on }
                }
            }
            AtlasRow(p, title: "Follow cursor", detail: "While listening or thinking, the orb stays beside your pointer.") {
                AtlasSwitch(palette: p, isOn: model.preferences.followCursor, label: "Follow cursor") { on in
                    model.updatePreferences { $0.followCursor = on }
                }
            }
            AtlasRow(p, title: "Guide drawings visible", detail: "Rings, arrows and step pills drawn on your screen in Guide mode.") {
                AtlasSwitch(palette: p, isOn: model.preferences.guideDrawingsVisible, label: "Guide drawings visible") { on in
                    model.updatePreferences { $0.guideDrawingsVisible = on }
                }
            }
        }
        AtlasCard(p, title: "Appearance") {
            AtlasRow(p, title: "Show in Dock", detail: "Pin OxEarth in the Dock with a full App menu and Quit. Use it if the menu-bar icon hides behind the MacBook notch.") {
                AtlasSwitch(palette: p, isOn: model.showInDock, label: "Show in Dock") { on in
                    model.setShowInDock(on)
                }
            }
        }
        AtlasCard(p, title: "Motion") {
            AtlasRow(p, title: "Pointer speed", detail: "How quickly the overlay moves. Gentle is easier to follow.") {
                AtlasSegmented(
                    palette: p, options: PointerSpeed.allCases, selected: model.preferences.pointerSpeed,
                    title: { $0.label }, onSelect: { speed in model.updatePreferences { $0.pointerSpeed = speed } }
                )
            }
        }
    }
}

// MARK: - Tab 2: Voice

extension VoiceInteractionMode {
    fileprivate var settingsDetail: String {
        switch self {
        case .pushToTalk: return "Zero cutoff: hold your shortcut and talk as long as you like. Release to send."
        case .handsFree: return "Say “Hey Earth”, or tap the mic. OxEarth sends when you are really finished."
        case .liveDuplex: return "Talk naturally in both directions. Your voice stops OxEarth mid-sentence."
        }
    }
}

private struct VoiceTab: View {
    @ObservedObject var model: SettingsViewModel
    @ObservedObject var voice: VoiceEngine
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let p = OxAtlas.palette(for: colorScheme)
        modeCard(p)
        micCard(p)
        pauseCard(p)
        sttCard(p)
        replyCard(p)
    }

    private func modeCard(_ p: OxAtlas.Palette) -> some View {
        AtlasCard(p, title: "How you talk to OxEarth") {
            AtlasSegmented(
                palette: p, options: VoiceInteractionMode.allCases, selected: voice.interactionMode,
                title: {
                    switch $0 {
                    case .pushToTalk: return "Push-to-Talk [Zero Cutoff]"
                    case .handsFree: return "Hands-Free “Hey Earth”"
                    case .liveDuplex: return "Duplex Live"
                    }
                },
                onSelect: { voice.setInteractionMode($0) }
            )
            Text(voice.interactionMode.settingsDetail)
                .font(AtlasFont.rowDetail)
                .foregroundColor(p.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if voice.interactionMode == .handsFree {
                AtlasRow(p, title: "Listen for “Hey Earth”", detail: "Always-on, on-device wake phrase.") {
                    AtlasSwitch(palette: p, isOn: voice.wakeWordEnabled, label: "Listen for Hey Earth") { voice.setWakeWordEnabled($0) }
                }
            }
        }
    }

    private func micCard(_ p: OxAtlas.Palette) -> some View {
        AtlasCard(p, title: "Microphone") {
            AtlasRow(p, title: "Input device", detail: "“System default” follows whatever macOS uses.") {
                Picker("Input device", selection: Binding(
                    get: { voice.selectedInputDeviceUID ?? "" },
                    set: { voice.selectInputDevice(uid: $0.isEmpty ? nil : $0) }
                )) {
                    Text("System default").tag("")
                    ForEach(voice.availableInputDevices) { device in
                        Text(device.name).tag(device.uid)
                    }
                }
                .labelsHidden()
                .frame(width: 230)
            }
            HStack {
                Spacer()
                AtlasButton(palette: p, title: "Refresh devices", icon: "arrow.clockwise", action: { voice.refreshInputDevices() })
            }
        }
    }

    private func pauseCard(_ p: OxAtlas.Palette) -> some View {
        AtlasCard(p, title: "Pause budget (hands-free)") {
            sliderRow(
                p, title: "Sentence finished", detail: "Quiet time after a complete sentence before sending.",
                value: voice.pauseBudget.completeSeconds, range: 1.0...4.0,
                set: { var b = voice.pauseBudget; b.completeSeconds = $0; voice.setPauseBudget(b) }
            )
            sliderRow(
                p, title: "Mid-sentence pause", detail: "Quiet time after a dangling clause (“open Chrome and…”).",
                value: voice.pauseBudget.midClauseSeconds, range: 1.8...5.0,
                set: { var b = voice.pauseBudget; b.midClauseSeconds = $0; voice.setPauseBudget(b) }
            )
        }
    }

    private func sliderRow(
        _ p: OxAtlas.Palette, title: String, detail: String, value: Double, range: ClosedRange<Double>, set: @escaping (Double) -> Void
    ) -> some View {
        AtlasRow(p, title: title, detail: detail) {
            HStack(spacing: 10) {
                Slider(value: Binding(get: { min(max(value, range.lowerBound), range.upperBound) }, set: set), in: range, step: 0.1)
                    .tint(p.emerald)
                    .frame(width: 170)
                Text(String(format: "%.1f s", value))
                    .font(OxTheme.Typography.clock)
                    .foregroundColor(p.inkSecondary)
                    .frame(width: 42, alignment: .trailing)
            }
        }
    }

    private func sttCard(_ p: OxAtlas.Palette) -> some View {
        AtlasCard(p, title: "Local offline speech model") {
            AtlasRow(p, title: "Speech-to-text model", detail: "Apple On-Device runs inside the app. The others run in the engine and need a restart.") {
                Picker("Speech-to-text model", selection: Binding(get: { model.sttModel }, set: { model.setSttModel($0) })) {
                    ForEach(SttModelChoice.allCases) { choice in
                        Text(choice.label).tag(choice)
                    }
                }
                .labelsHidden()
                .frame(width: 200)
            }
        }
    }

    private func replyCard(_ p: OxAtlas.Palette) -> some View {
        AtlasCard(p, title: "Spoken replies") {
            AtlasRow(p, title: "Read answers aloud", detail: "Speech stops the moment you talk or press a shortcut.") {
                AtlasSwitch(palette: p, isOn: model.spokenReplies, label: "Read answers aloud") { model.setSpokenReplies($0) }
            }
            HStack(spacing: 8) {
                AtlasButton(palette: p, title: "Test voice", icon: "speaker.wave.2.fill", action: { model.testVoice() })
                AtlasButton(palette: p, title: "Stop", icon: "stop.fill", action: { model.stopVoiceTest() })
            }
        }
    }
}

// MARK: - Tab 3: Models & providers

private struct ModelsTab: View {
    @ObservedObject var model: SettingsViewModel
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let p = OxAtlas.palette(for: colorScheme)
        AtlasCard(p, title: "Provider") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 8)], spacing: 8) {
                ForEach(LLMProviderChoice.allCases) { choice in
                    providerChip(p, choice)
                }
            }
        }
        AtlasCard(p, title: "Connection") {
            VStack(alignment: .leading, spacing: 4) {
                Text("Base URL").font(AtlasFont.rowDetail).foregroundColor(p.inkSecondary)
                AtlasField(palette: p, placeholder: model.provider.defaultBaseURL.isEmpty ? "https://your-server.example.com/v1" : model.provider.defaultBaseURL, text: $model.baseURL, mono: true)
                if model.provider == .local {
                    HStack(spacing: 8) {
                        AtlasButton(palette: p, title: "Ollama :11434", action: { model.useLocalServer(port: 11434) })
                        AtlasButton(palette: p, title: "LM Studio :1234", action: { model.useLocalServer(port: 1234) })
                    }
                    .padding(.top, 4)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Model name").font(AtlasFont.rowDetail).foregroundColor(p.inkSecondary)
                AtlasField(palette: p, placeholder: model.provider.defaultModel.isEmpty ? "your-model-id" : model.provider.defaultModel, text: $model.modelName, mono: true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(model.provider.needsKey ? "API key" : "API key (not needed for a local server)")
                    .font(AtlasFont.rowDetail).foregroundColor(p.inkSecondary)
                AtlasField(palette: p, placeholder: model.hasSavedKey ? "Saved in Keychain · type to replace" : "Paste your key", text: $model.apiKeyInput, secure: true, mono: true)
                if model.hasSavedKey {
                    AtlasNotice(palette: p, text: "A key for \(model.provider.title) is stored in the macOS Keychain.", icon: "key.fill")
                }
            }
            HStack(spacing: 8) {
                AtlasButton(palette: p, title: "Save & switch", style: .primary, icon: "checkmark", action: { model.saveProvider() })
                AtlasButton(palette: p, title: "Use defaults", action: { model.useProviderDefaults() })
                if model.hasSavedKey {
                    AtlasButton(palette: p, title: "Remove saved key", style: .danger, action: { model.clearProviderKey() })
                }
            }
            AtlasNotice(palette: p, text: model.providerNotice, isError: model.providerNoticeIsError)
            if let issue = model.egressIssue {
                VStack(alignment: .leading, spacing: 6) {
                    AtlasNotice(palette: p, text: issue, isError: true, icon: "network.badge.shield.half.filled")
                    if let host = model.egressIssueHost {
                        AtlasButton(palette: p, title: "Allow \(host)", icon: "plus", action: { model.allowProviderHost() })
                    }
                }
            }
        }
    }

    private func providerChip(_ p: OxAtlas.Palette, _ choice: LLMProviderChoice) -> some View {
        let selected = model.provider == choice
        return Button(action: { model.selectProvider(choice) }) {
            VStack(alignment: .leading, spacing: 2) {
                Text(choice.title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(selected ? p.emerald : p.ink)
                    .lineLimit(1)
                Text(choice.badge)
                    .font(OxTheme.Typography.micro)
                    .foregroundColor(p.inkTertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(selected ? p.emeraldWash : p.sunken)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(selected ? p.emerald.opacity(0.6) : p.hairline, lineWidth: selected ? 1.5 : 1)
                    )
            )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Tab 4: Safety & egress

private struct SafetyTab: View {
    @ObservedObject var model: SettingsViewModel
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let p = OxAtlas.palette(for: colorScheme)
        AtlasCard(p, title: "Actions") {
            AtlasRow(p, title: "Confirm risky actions", detail: "Sends, deletes, purchases and terminal input always ask first. The safety gate can't be turned off from here.") {
                HStack(spacing: 8) {
                    Text("Always on")
                        .font(OxTheme.Typography.micro)
                        .foregroundColor(p.emerald)
                    Toggle("Confirm risky actions", isOn: .constant(true))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .tint(p.emerald)
                        .disabled(true)
                }
            }
            AtlasRow(p, title: "Drive Mode consent", detail: "Drive moves your real mouse and keyboard. It stays locked until you allow it. Move the mouse to pause.") {
                AtlasSwitch(palette: p, isOn: model.driveConsent, label: "Drive Mode consent") { model.setDriveConsent($0) }
            }
            AtlasRow(p, title: "Terminal Shell Guard", detail: "Typing into Terminal, iTerm and other shells always needs your approval.") {
                HStack(spacing: 5) {
                    Image(systemName: "checkmark.shield.fill")
                    Text("Active")
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(p.emerald)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(p.emeraldWash))
            }
        }
        egressCard(p)
    }

    private func egressCard(_ p: OxAtlas.Palette) -> some View {
        AtlasCard(p, title: "Egress allowlist") {
            AtlasRow(p, title: "Local-only", detail: "Never send anything off this Mac. Only a local model (Ollama, LM Studio) will work.") {
                AtlasSwitch(palette: p, isOn: model.egress.localOnly, label: "Local-only") { model.setLocalOnly($0) }
            }
            Text(model.egressFileExists
                 ? "Cloud model hosts the engine may call. Everything else is blocked."
                 : "No policy yet, so the engine may call your configured HTTPS provider. Adding a host or turning on Local-only creates the policy and blocks everything not listed.")
                .font(AtlasFont.rowDetail)
                .foregroundColor(p.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if model.egress.allowedHosts.isEmpty && model.egressFileExists {
                Text("No hosts allowed yet.")
                    .font(AtlasFont.rowDetail)
                    .foregroundColor(p.inkTertiary)
            }
            ForEach(model.egress.allowedHosts, id: \.self) { host in
                HStack {
                    Image(systemName: "network")
                        .foregroundColor(p.sapphire)
                    Text(host)
                        .font(OxTheme.Typography.mono)
                        .foregroundColor(p.ink)
                    Spacer()
                    Button(action: { model.removeEgressHost(host) }) {
                        Image(systemName: "xmark.circle.fill").foregroundColor(p.inkTertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove \(host)")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(p.sunken))
            }
            HStack(spacing: 8) {
                AtlasField(palette: p, placeholder: "api.openai.com or *.example.com", text: $model.newEgressHost, mono: true)
                AtlasButton(palette: p, title: "Allow", style: .primary, icon: "plus", action: { model.addEgressHost() })
            }
            AtlasNotice(palette: p, text: model.egressNotice, isError: false)
            if let problem = model.egressProblem {
                AtlasNotice(palette: p, text: problem, isError: true)
            }
            Text("Saved to ~/.oxearth/egress_policy.json (owner-only).")
                .font(OxTheme.Typography.monoSmall)
                .foregroundColor(p.inkTertiary)
        }
    }
}

// MARK: - Tab 5: Shortcuts

private struct ShortcutsTab: View {
    @ObservedObject var shortcuts: ShortcutSettingsModel
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let p = OxAtlas.palette(for: colorScheme)
        AtlasCard(p, title: "Global shortcuts") {
            ForEach(Array(ShortcutAction.allCases.enumerated()), id: \.element.id) { index, action in
                if index > 0 { Rectangle().fill(p.hairline).frame(height: 1) }
                ShortcutRecorderView(action: action, model: shortcuts)
            }
        }
        AtlasCard(p, title: "Good to know") {
            Text("Press Record, then your shortcut. Esc cancels, Delete restores the default.")
                .font(AtlasFont.rowDetail)
                .foregroundColor(p.inkSecondary)
            Text("Push-to-Talk as a held modifier (Right ⌥, Fn) types nothing. A modifier + key chord is captured completely, so it never types a stray space into the app you are using.")
                .font(AtlasFont.rowDetail)
                .foregroundColor(p.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("Hold Right ⌥ for about a fifth of a second to talk. Tapping Space with it opens the Command Pill (⌥Space) instead. ⌘⇧O always works as a backup.")
                .font(AtlasFont.rowDetail)
                .foregroundColor(p.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if let message = shortcuts.message, shortcuts.recording == nil {
                AtlasNotice(palette: p, text: message, isError: true)
            }
        }
    }
}

// MARK: - Tab 6: Privacy

private struct PrivacyTab: View {
    @ObservedObject var model: SettingsViewModel
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let p = OxAtlas.palette(for: colorScheme)
        VStack(alignment: .leading, spacing: 16) {
            privateAppsCard(p)
            hintsCard(p)
            permissionsCard(p)
        }
        .onAppear { model.refreshRunningApps() }
    }

    private func privateAppsCard(_ p: OxAtlas.Palette) -> some View {
        AtlasCard(p, title: "Private apps") {
            Text("When one of these apps is in front, OxEarth sends no screenshot and no controls, and pauses any task.")
                .font(AtlasFont.rowDetail)
                .foregroundColor(p.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(model.privateApps, id: \.self) { app in
                HStack {
                    Image(systemName: "eye.slash.fill").foregroundColor(p.amber)
                    Text(app).font(OxTheme.Typography.mono).foregroundColor(p.ink)
                    Spacer()
                    Button(action: { model.removePrivateApp(app) }) {
                        Image(systemName: "xmark.circle.fill").foregroundColor(p.inkTertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove \(app)")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(p.sunken))
            }
            HStack(spacing: 8) {
                AtlasField(palette: p, placeholder: "App name or bundle ID (com.apple.Notes)", text: $model.newPrivateApp, mono: true)
                AtlasButton(palette: p, title: "Add", style: .primary, icon: "plus", action: { model.addPrivateApp() })
            }
            Menu {
                ForEach(model.runningApps) { app in
                    Button("\(app.name) — \(app.bundleID)") { model.addPrivateApp(app.bundleID) }
                }
            } label: {
                Label("Add a running app…", systemImage: "app.badge")
                    .font(.system(size: 12, weight: .semibold))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }

    private func hintsCard(_ p: OxAtlas.Palette) -> some View {
        AtlasCard(p, title: "Per-app private hints") {
            Text("Notes only you write, such as “the Send button is bottom-right”. They help the planner and are never quoted back.")
                .font(AtlasFont.rowDetail)
                .foregroundColor(p.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(model.hintKeys, id: \.self) { key in
                        let selected = model.selectedHintApp == key
                        Button(action: { model.selectHintApp(key) }) {
                            Text(key)
                                .font(.system(size: 12, weight: selected ? .semibold : .medium))
                                .foregroundColor(selected ? p.emerald : p.ink)
                                .lineLimit(1)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(selected ? p.emeraldWash : p.sunken))
                        }
                        .buttonStyle(.plain)
                    }
                    HStack(spacing: 6) {
                        AtlasField(palette: p, placeholder: "Add app…", text: $model.newHintApp)
                        Button(action: { model.addHintApp() }) {
                            Image(systemName: "plus.circle.fill").font(.system(size: 18)).foregroundColor(p.emerald)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Add app hint")
                    }
                }
                .frame(width: 210)

                VStack(alignment: .leading, spacing: 8) {
                    if let selected = model.selectedHintApp {
                        Text(selected).font(AtlasFont.rowTitle).foregroundColor(p.ink)
                        TextEditor(text: $model.hintDraft)
                            .font(.system(size: 12.5))
                            .scrollContentBackground(.hidden)
                            .padding(6)
                            .frame(height: 150)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(p.sunken)
                                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(p.strongHairline, lineWidth: 1))
                            )
                        HStack {
                            Text("\(model.hintDraft.count)/\(AppNotesStore.maxNote)")
                                .font(OxTheme.Typography.monoSmall)
                                .foregroundColor(model.hintDraft.count > AppNotesStore.maxNote ? p.coral : p.inkTertiary)
                            Spacer()
                            AtlasButton(palette: p, title: "Delete", style: .danger, action: { model.deleteHint(selected) })
                            AtlasButton(palette: p, title: "Save", style: .primary, action: { model.saveHint() })
                        }
                    } else {
                        Text("Pick an app, or add one, to write a hint.")
                            .font(AtlasFont.rowDetail)
                            .foregroundColor(p.inkTertiary)
                    }
                    AtlasNotice(palette: p, text: model.hintNotice, isError: model.hintNoticeIsError)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Text("Saved to ~/.oxearth/app_notes.json (owner-only).")
                .font(OxTheme.Typography.monoSmall)
                .foregroundColor(p.inkTertiary)
        }
    }

    private func permissionsCard(_ p: OxAtlas.Palette) -> some View {
        AtlasCard(p, title: "Permissions") {
            ForEach(model.permissions) { row in
                HStack(spacing: 10) {
                    Image(systemName: row.granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .foregroundColor(row.granted ? p.emerald : p.amber)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(row.title).font(AtlasFont.rowTitle).foregroundColor(p.ink)
                        Text(row.detail).font(AtlasFont.rowDetail).foregroundColor(p.inkSecondary)
                    }
                    Spacer()
                    Text(row.granted ? "Granted" : "Needed")
                        .font(OxTheme.Typography.micro)
                        .foregroundColor(row.granted ? p.emerald : p.amber)
                    AtlasButton(palette: p, title: "Open Settings", action: { model.openPrivacyPane(row.pane) })
                }
            }
            HStack {
                Spacer()
                AtlasButton(palette: p, title: "Refresh", icon: "arrow.clockwise", action: { model.refreshPermissions() })
            }
        }
    }
}

// MARK: - Tab 7: About & updates

private struct AboutTab: View {
    @ObservedObject var model: SettingsViewModel
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let p = OxAtlas.palette(for: colorScheme)
        AtlasCard(p, title: "OxEarth") {
            HStack(spacing: 14) {
                Image(systemName: "globe.americas.fill")
                    .font(.system(size: 34))
                    .foregroundColor(p.emerald)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Version \(UpdateCheck.appVersion)")
                        .font(.system(size: 18, weight: .semibold, design: .serif))
                        .foregroundColor(p.ink)
                    Text("Acts on your Mac for you, and shows its work.")
                        .font(AtlasFont.rowDetail)
                        .foregroundColor(p.inkSecondary)
                }
            }
        }
        AtlasCard(p, title: "Updates") {
            updateBody(p)
        }
        AtlasCard(p, title: "Documentation") {
            HStack(spacing: 8) {
                ForEach(["README.md", "CHANGELOG.md", "SECURITY.md"], id: \.self) { name in
                    AtlasButton(palette: p, title: name.replacingOccurrences(of: ".md", with: ""), icon: "doc.text", disabled: !model.docExists(name), action: { model.openDoc(name) })
                }
                AtlasButton(palette: p, title: "Data folder", icon: "folder", action: { model.openDataFolder() })
            }
        }
    }

    @ViewBuilder
    private func updateBody(_ p: OxAtlas.Palette) -> some View {
        switch model.update {
        case .idle:
            AtlasButton(palette: p, title: "Check for Updates", style: .primary, icon: "arrow.down.circle", action: { model.checkForUpdates() })
        case .checking:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Checking…").font(AtlasFont.rowDetail).foregroundColor(p.inkSecondary)
            }
        case .upToDate:
            AtlasNotice(palette: p, text: "You're up to date (\(UpdateCheck.appVersion)).")
            AtlasButton(palette: p, title: "Check again", action: { model.checkForUpdates() })
        case .available(let manifest, _):
            AtlasNotice(palette: p, text: "Version \(manifest.version) is available. Its signature is genuine.", icon: "checkmark.seal.fill")
            if !manifest.releaseNotes.isEmpty {
                Text(manifest.releaseNotes)
                    .font(AtlasFont.rowDetail)
                    .foregroundColor(p.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            AtlasButton(palette: p, title: "Download & verify", style: .primary, icon: "arrow.down.to.line", action: { model.downloadUpdate() })
        case .downloading(let text):
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(text).font(AtlasFont.rowDetail).foregroundColor(p.inkSecondary)
            }
        case .ready(let file):
            AtlasNotice(palette: p, text: "Downloaded and checked: \(file.lastPathComponent). Open it to install.", icon: "checkmark.seal.fill")
            AtlasButton(palette: p, title: "Show in Finder", icon: "folder", action: { NSWorkspace.shared.activateFileViewerSelecting([file]) })
        case .failed(let message):
            AtlasNotice(palette: p, text: message, isError: true)
            AtlasButton(palette: p, title: "Try again", action: { model.checkForUpdates() })
        }
    }
}
