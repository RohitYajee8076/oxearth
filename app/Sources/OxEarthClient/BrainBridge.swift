import AppKit
import Foundation
import OxEarthCore

private final class CancellationTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var globalEpoch: UInt64 = 0
    private var cancelledOrbits: Set<String> = []

    func currentEpoch() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return globalEpoch
    }

    func cancelAll(activeOrbitIds: [String]) {
        lock.lock()
        globalEpoch &+= 1
        for id in activeOrbitIds {
            cancelledOrbits.insert(id)
        }
        lock.unlock()
    }

    func cancelOrbit(_ orbitId: String) {
        lock.lock()
        cancelledOrbits.insert(orbitId)
        lock.unlock()
    }

    func isCancelled(orbitId: String?, sinceEpoch: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if globalEpoch != sinceEpoch { return true }
        if let oid = orbitId, cancelledOrbits.contains(oid) { return true }
        return false
    }

    func isOrbitCancelled(_ orbitId: String?) -> Bool {
        guard let oid = orbitId else { return false }
        lock.lock()
        defer { lock.unlock() }
        return cancelledOrbits.contains(oid)
    }

    func clearOrbit(_ orbitId: String) {
        lock.lock()
        cancelledOrbits.remove(orbitId)
        lock.unlock()
    }
}

private final class PipeLineBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private var lastNonEmptyLine: String = ""

    func appendAndExtractLines(_ data: Data) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        buffer.append(data)
        var lines: [String] = []
        while let nl = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer[..<nl]
            buffer.removeSubrange(...nl)
            if let str = String(data: lineData, encoding: .utf8) {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                lines.append(trimmed)
                if !trimmed.isEmpty {
                    lastNonEmptyLine = String(trimmed.prefix(160))
                }
            }
        }
        // Prevent unbounded growth if a subprocess emits massive output without newlines
        if buffer.count > 65_536 {
            if let str = String(data: buffer, encoding: .utf8) {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    lastNonEmptyLine = String(trimmed.prefix(160))
                }
            }
            buffer.removeAll(keepingCapacity: false)
        }
        return lines
    }

    func flushRemainingLine() -> String {
        lock.lock()
        defer { lock.unlock() }
        if !buffer.isEmpty, let str = String(data: buffer, encoding: .utf8) {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                lastNonEmptyLine = String(trimmed.prefix(160))
            }
            buffer.removeAll(keepingCapacity: false)
        }
        return lastNonEmptyLine
    }

    func latestLine() -> String {
        lock.lock()
        defer { lock.unlock() }
        return lastNonEmptyLine
    }
}

/// Which speech model transcribes audio for the Brain. Apple On-Device runs inside the app; the others run in the Brain.
public enum SttModelChoice: String, CaseIterable, Identifiable, Sendable {
    case apple, parakeetV3, whisperSmall, whisperTurbo

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .apple: return "Apple On-Device"
        case .parakeetV3: return "Parakeet v3 ONNX"
        case .whisperSmall: return "Whisper Small"
        case .whisperTurbo: return "Whisper Turbo"
        }
    }

    /// The Brain's local model key, or `nil` when Apple On-Device handles speech.
    public var brainModelKey: String? {
        switch self {
        case .apple: return nil
        case .parakeetV3: return "parakeet:v3"
        case .whisperSmall: return "whisper:small"
        case .whisperTurbo: return "whisper:turbo"
        }
    }
}

/// Settings the app and the bridge both read. Everything here persists in `UserDefaults` (or the Keychain for secrets).
public enum OxPreferences {
    public static let spokenRepliesKey = "oxearth.tts.spokenReplies"
    public static let driveConsentKey = "oxearth.safety.driveConsent"
    public static let sttModelKey = "oxearth.stt.model"
    public static let privateAppsKey = "oxearth.privacy.privateApps"

    /// Keychain accounts. The provider is only honored while it was saved for the Base URL now in the Keychain, so a
    /// later change to the URL elsewhere (the setup guide) can never leave a stale provider behind.
    public static let llmProviderAccount = "LLM_PROVIDER"
    public static let llmProviderBaseURLAccount = "LLM_PROVIDER_FOR_URL"

    public static func apiKeyAccount(forProvider id: String) -> String { "LLM_API_KEY.\(id)" }

    public static var spokenReplies: Bool {
        get { UserDefaults.standard.bool(forKey: spokenRepliesKey) }
        set { UserDefaults.standard.set(newValue, forKey: spokenRepliesKey) }
    }

    /// Drive mode moves the real mouse and keyboard, so it stays locked until the user opts in.
    public static var driveConsent: Bool {
        get { UserDefaults.standard.bool(forKey: driveConsentKey) }
        set { UserDefaults.standard.set(newValue, forKey: driveConsentKey) }
    }

    public static var sttModel: SttModelChoice {
        get { UserDefaults.standard.string(forKey: sttModelKey).flatMap(SttModelChoice.init(rawValue:)) ?? .apple }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: sttModelKey) }
    }

    /// Bundle IDs or app names whose windows OxEarth must never look at.
    public static var privateApps: [String] {
        get { (UserDefaults.standard.array(forKey: privateAppsKey) as? [String]) ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: privateAppsKey) }
    }

    /// Extra environment for the Brain, from the speech-model choice.
    public static func sttEnvironment(for choice: SttModelChoice = sttModel) -> [String: String] {
        guard let key = choice.brainModelKey else { return [:] }
        return ["OXEARTH_STT_BACKEND": "local_onnx", "OXEARTH_STT_MODEL": key]
    }

    public static func isPrivateApp(bundleID: String, name: String, in list: [String]) -> Bool {
        guard !list.isEmpty else { return false }
        let id = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let app = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return list.contains { entry in
            let key = entry.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !key.isEmpty && (key == id || key == app)
        }
    }
}

/// One past orbit as stored in `~/.oxearth/orbits.json`, with the fields History shows.
public struct OrbitHistoryEntry: Identifiable, Equatable, Sendable {
    public let summary: OrbitSummary
    public let title: String
    public let goal: String
    public let createdAt: Date?
    public let llmCalls: Int

    public var id: String { summary.id }
}

public enum OrbitHistoryStore {
    public static let maxBytes = 16 * 1024 * 1024

    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".oxearth/orbits.json")
    }

    /// Reads the orbit log, newest first. A missing, oversized, foreign-owned or symlinked file yields an empty list.
    public static func load(from url: URL = defaultURL, limit: Int = 500) -> [OrbitHistoryEntry] {
        var info = stat()
        guard lstat(url.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(),
              info.st_size > 0, Int(info.st_size) <= maxBytes,
              let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) else { return [] }

        let rawOrbits: [[String: Any]]
        if let wrapped = root as? [String: Any] {
            rawOrbits = (wrapped["orbits"] as? [[String: Any]]) ?? []
        } else {
            rawOrbits = (root as? [[String: Any]]) ?? []
        }

        let decoder = JSONDecoder()
        var entries: [(index: Int, entry: OrbitHistoryEntry)] = []
        for (index, raw) in rawOrbits.enumerated() {
            var dict = raw
            let prompt = (raw["prompt"] as? String) ?? ""
            let title = ((raw["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let goal = ((raw["goal"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                dict["prompt"] = goal.isEmpty ? title : goal
            }
            guard let encoded = try? JSONSerialization.data(withJSONObject: dict),
                  let summary = try? decoder.decode(OrbitSummary.self, from: encoded),
                  !summary.prompt.isEmpty else { continue }
            let created = (raw["created_at"] as? String).flatMap(parseDate)
            entries.append((
                index,
                OrbitHistoryEntry(
                    summary: summary,
                    title: title.isEmpty ? summary.prompt : title,
                    goal: goal.isEmpty ? summary.prompt : goal,
                    createdAt: created,
                    llmCalls: (raw["llm_calls"] as? Int) ?? 0
                )
            ))
        }
        let sorted = entries.sorted { lhs, rhs in
            let l = lhs.entry.createdAt ?? .distantPast
            let r = rhs.entry.createdAt ?? .distantPast
            return l == r ? lhs.index < rhs.index : l > r
        }
        return Array(sorted.prefix(max(0, limit)).map(\.entry))
    }

    private static func parseDate(_ raw: String) -> Date? {
        let plain = ISO8601DateFormatter()
        if let date = plain.date(from: raw) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: raw)
    }
}

/// How to start the Python Brain: resolved without touching the file system so it can be unit-tested.
public struct BrainLaunchSpec: Equatable, Sendable {
    public let executable: URL
    public let arguments: [String]
    public let workingDirectory: URL
    public let extraEnv: [String: String]

    public init(executable: URL, arguments: [String], workingDirectory: URL, extraEnv: [String: String]) {
        self.executable = executable
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.extraEnv = extraEnv
    }

    /// The directory passed as `--flows-dir`, if any.
    public var flowsDirectory: URL? {
        guard let flag = arguments.firstIndex(of: "--flows-dir"), arguments.indices.contains(flag + 1) else { return nil }
        return URL(fileURLWithPath: arguments[flag + 1], isDirectory: true)
    }
}

@MainActor
public final class BrainBridge: ObservableObject {
    @Published public var connected: Bool = false
    @Published public var statusText: String = "Starting OxEarth engine…"
    @Published public var modelName: String = ""
    @Published public var llmConfigured: Bool = false
    @Published public var mode: OxMode = .background
    @Published public var parallelBrowserOrbit: Bool = false
    @Published public var companionState: CompanionState = .idle
    @Published public var flows: [WorkflowSummary] = []
    @Published public var orbits: [OrbitSummary] = []
    @Published public var watchers: [WatcherSummary] = []
    @Published public var chromeProfiles: [ChromeProfileInfo] = []
    @Published public var canPinLastTask: Bool = false
    @Published public var lastSummary: String = ""
    @Published public var lastAnswer: String = ""
    @Published public var lastTaskOK: Bool = true
    @Published public var lastClocks: SixClocks?
    @Published public var liveDuplexActive: Bool = false
    /// Fired when a task finishes with an answer or failure so the UI can show the full readable response.
    public var onAnswerReady: ((_ ok: Bool, _ text: String, _ stepsCount: Int) -> Void)?
    public var onLiveFlush: (() -> Void)?
    public var onLiveAudioOut: ((_ pcm: Data, _ sampleRate: Int) -> Void)?
    public var onVoiceTranscript: ((_ text: String, _ speculative: Bool) -> Void)?

    public func dismissAnswer() {
        lastAnswer = ""
        lastSummary = ""
    }
    @Published public var privacyHeldReason: String?
    @Published public var zeroReplays: Int = 0
    @Published public var callsAvoided: Int = 0
    /// Approval requests waiting their turn. The head is the one on screen, so parallel orbits never overwrite each other's Confirm Pill.
    @Published public private(set) var pendingConfirmQueue: [PendingConfirmation] = []
    /// The orbit whose Guide step is on screen right now, and whether the Brain is waiting for Next Step / Done.
    @Published public private(set) var activeGuideOrbitId: String?
    @Published public private(set) var isGuideWaiting: Bool = false

    /// Every Chrome profile found on this Mac (no cap).
    public var allChromeProfiles: [ChromeProfileInfo] { chromeProfiles }

    public let overlay = OverlayController()
    public let screenCapture = ContinuousScreenCapture()

    private var brainProcess: Process?
    /// PID plus kernel start time of the Brain we spawned, so a recycled PID is never mistaken for it.
    private var brainIdentity: ProcessIdentity?
    private var activeGuideStep: Int?

    /// A Confirm Pill "Allow" waiting for the action it approved to be dispatched.
    private struct ApprovedConfirmation {
        let confirmId: String
        let command: String
        let orbitId: String?
        let frameHash: String
        let approvedAt: TimeInterval
    }
    private var approvedConfirmations: [ApprovedConfirmation] = []
    private static let approvalLifetime: TimeInterval = 120
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?
    private var wsTask: URLSessionWebSocketTask?
    private var ownerToken: String = ""
    private var lastWSURL: String?
    private var sessionGeneration: UInt64 = 0
    private var restartAttempt: Int = 0
    private var wsReconnectAttempt: Int = 0
    private var restartWorkItem: DispatchWorkItem?
    private var latestSnapshot: LiveSnapshot = LiveSnapshot(
        frontApp: "", bundleID: "", pid: 0, windowTitle: "", activeURL: "",
        screenWidth: 1440, screenHeight: 900, elements: [], secureFieldHeld: false,
        frameHash: "no-ax", elementRefs: [:]
    )
    private var pendingOutgoing: [[String: Any]] = []
    private var frameTimer: Timer?
    private var lastAXCaptureAt: TimeInterval = 0
    private var snapshotInFlight = false
    private var lastStreamPushAt: TimeInterval = 0
    private var isStopping = false
    private var didConnectReady = false
    private var activeLocalOrbitId: String?
    private var localOrbitStartTime: TimeInterval = 0
    private let cancellation = CancellationTracker()

    private let actionQueue = DispatchQueue(label: "dev.oxearth.action", qos: .userInteractive)
    private let captureQueue = DispatchQueue(label: "dev.oxearth.capture", qos: .utility)

    public var activeOrbitCount: Int {
        orbits.filter(\.isActive).count
    }

    public init(isolatedSample: Bool = false) {
        if isolatedSample { return }
        self.chromeProfiles = AXInspector.discoverChromeProfiles()
        overlay.applyPreferences(OverlayPreferences.load())

        overlay.onConfirmDecision = { [weak self] cid, nonce, allow in
            guard let self else { return }
            let pending = self.pendingConfirmQueue.first(where: { $0.confirmId == cid })
            self.removeConfirmations { $0.confirmId == cid }
            let targetPID = self.latestSnapshot.pid > 0 ? self.latestSnapshot.pid : nil
            self.actionQueue.async {
                let fresh = AXInspector.captureFrontApp(targetPID: targetPID)
                Task { @MainActor in
                    if fresh.frameHash != "no-ax" {
                        self.latestSnapshot = fresh
                    }
                    let boundHash = fresh.frameHash != "no-ax" ? fresh.frameHash : self.latestSnapshot.frameHash
                    // Remember exactly what the user approved, so only that action is dispatched with strict frame binding.
                    if allow, let pending {
                        self.recordApproval(for: pending, frameHash: boundHash)
                    }
                    self.sendJSON([
                        "type": "confirm.response",
                        "confirm_id": cid,
                        "ticket_nonce": nonce,
                        "frame_hash": boundHash,
                        "allow": allow,
                    ])
                }
            }
        }

        overlay.onGuideNext = { [weak self] in
            guard let self else { return }
            self.guideNext(orbitId: self.activeGuideOrbitId)
        }
        overlay.onGuideDone = { [weak self] in
            guard let self else { return }
            self.guideDone(orbitId: self.activeGuideOrbitId)
        }
        // Overlay ink, the Guide pill and the Confirm Pill never appear in screenshots sent to the Brain.
        overlay.onWindowIDsChanged = { [weak self] ids in
            self?.screenCapture.setExcludedWindowIDs(ids)
        }

        // Continuous SCStream -> change-gated frame.update (with profiles & dirty_rect) pushed automatically!
        screenCapture.onFrameReady = { [weak self] frame, dirtyRect, changed in
            guard let self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            Task { @MainActor in
                guard self.connected else { return }
                self.privacyHeldReason = nil
                // While an orbit is driving, changed frames flow at up to ~10 fps so every step sees a fresh screen.
                let orbitActive = self.activeOrbitCount > 0
                let minGap: TimeInterval = changed ? (orbitActive ? 0.10 : 0.35) : 6.0
                guard (now - self.lastStreamPushAt) >= minGap else { return }
                // A frame dropped by `snapshotInFlight` must NOT consume the gap, or the next frame would be throttled too.
                if self.pushContinuousFrame(frame, dirtyRect: dirtyRect) {
                    self.lastStreamPushAt = now
                }
            }
        }

        screenCapture.onPrivacyHoldDecision = { [weak self] decision in
            Task { @MainActor in
                guard let self else { return }
                self.privacyHeldReason = decision.reason
                if self.connected {
                    self.sendJSON([
                        "type": "frame.update",
                        "frame_hash": "secure-held",
                        "secure_field_held": true,
                        "masked_rect_count": 0,
                        "privacy_kind": decision.kind.rawValue,
                        "privacy_reason": decision.reason,
                        "elements": [],
                    ])
                }
            }
        }

        screenCapture.onPrivacyClear = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.privacyHeldReason = nil
                if self.connected {
                    self.pushSnapshot(includeScreenshot: false)
                }
            }
        }
    }

    // MARK: - Settings

    /// Re-reads the saved General settings, refreshes Chrome profiles, and drops Drive mode if consent was withdrawn.
    /// Pass `restartEngine` after changing provider, speech model or egress policy, which the Brain reads at launch.
    public func reloadSettings(restartEngine: Bool = false) {
        overlay.applyPreferences(OverlayPreferences.load())
        chromeProfiles = AXInspector.discoverChromeProfiles()
        if mode == .drive && !OxPreferences.driveConsent {
            mode = .background
            sendJSON(["type": "mode.set", "mode": OxMode.background.rawValue])
        }
        if restartEngine { restart() }
    }

    /// Past orbits from `~/.oxearth/orbits.json`, newest first.
    public func loadOrbitHistory() -> [OrbitSummary] {
        OrbitHistoryStore.load().map(\.summary)
    }

    // MARK: - Confirm Pill approvals

    private func recordApproval(for pending: PendingConfirmation, frameHash: String) {
        let now = ProcessInfo.processInfo.systemUptime
        approvedConfirmations.removeAll { now - $0.approvedAt > Self.approvalLifetime }
        approvedConfirmations.append(ApprovedConfirmation(
            confirmId: pending.confirmId,
            command: pending.command,
            orbitId: pending.orbitId,
            frameHash: frameHash,
            approvedAt: now
        ))
        if approvedConfirmations.count > 16 { approvedConfirmations.removeFirst(approvedConfirmations.count - 16) }
    }

    /// Finds, and uses up, the approval that matches this dispatch. A dispatch with no matching Confirm Pill approval gets nothing.
    private func takeApproval(confirmId: String?, command: String, orbitId: String?, expectedHash: String?) -> ApprovedConfirmation? {
        let now = ProcessInfo.processInfo.systemUptime
        approvedConfirmations.removeAll { now - $0.approvedAt > Self.approvalLifetime }
        let index = approvedConfirmations.firstIndex { approved in
            guard approved.command == command else { return false }
            if let confirmId, !confirmId.isEmpty { return approved.confirmId == confirmId }
            guard approved.orbitId == orbitId else { return false }
            if let expectedHash, !expectedHash.isEmpty { return approved.frameHash == expectedHash }
            return true
        }
        return index.map { approvedConfirmations.remove(at: $0) }
    }

    /// Arguments handed to the native executor. Only a real Confirm Pill approval may carry `confirm_id` / `confirmed`
    /// (that is what turns on strict frame-hash binding), and a `scroll` target is always a clean, finite x/y pair.
    nonisolated static func executionArguments(
        command: String,
        args: [String: Any],
        targetFrame: RectBox?,
        approval: (confirmId: String, confirmed: Bool)?
    ) -> [String: Any] {
        var out = args
        for key in ["confirm_id", "confirmed", "confirm_approved"] { out.removeValue(forKey: key) }
        if let approval {
            out["confirm_id"] = approval.confirmId
            out["confirmed"] = approval.confirmed
        }
        if command == "scroll" {
            func number(_ key: String) -> Double? {
                let value: Double?
                if let n = args[key] as? NSNumber { value = n.doubleValue }
                else if let s = args[key] as? String { value = Double(s.trimmingCharacters(in: .whitespaces)) }
                else { value = nil }
                guard let value, value.isFinite, abs(value) <= 100_000 else { return nil }
                return value
            }
            out.removeValue(forKey: "x")
            out.removeValue(forKey: "y")
            if let x = number("x"), let y = number("y") {
                out["x"] = x
                out["y"] = y
            } else if let frame = targetFrame {
                out["x"] = frame.centerX
                out["y"] = frame.centerY
            }
        }
        return out
    }

    // MARK: - Live Duplex & Speculative Early STT

    public func startLiveDuplex(provider: String? = nil, sampleRate: Int = 24_000) {
        var payload: [String: Any] = ["type": "live.start", "sample_rate": sampleRate]
        if let provider, !provider.isEmpty { payload["provider"] = provider }
        sendJSON(payload)
    }

    public func sendLiveAudioPCM(_ pcm: Data) {
        guard connected, liveDuplexActive, !pcm.isEmpty else { return }
        sendRawJSON(["type": "live.audio", "pcm_b64": pcm.base64EncodedString()])
    }

    public func stopLiveDuplex() {
        liveDuplexActive = false
        guard connected else { return }
        sendRawJSON(["type": "live.stop"])
    }

    public func sendVoiceAudioPCM(_ pcm: Data, autoRun: Bool = false) {
        guard connected, !pcm.isEmpty else { return }
        sendRawJSON(["type": "voice.audio", "pcm_b64": pcm.base64EncodedString(), "auto_run": autoRun])
    }

    public func commitVoiceAudio(autoRun: Bool = false) {
        guard connected else { return }
        sendRawJSON(["type": "voice.commit", "auto_run": autoRun])
    }

    // MARK: - Guide

    /// Moves a waiting Guide to its next step.
    public func guideNext(orbitId: String?) {
        sendGuideSignal(type: "guide.next", orbitId: orbitId)
    }

    /// Tells a waiting Guide that the user finished the whole task.
    public func guideDone(orbitId: String?) {
        sendGuideSignal(type: "guide.done", orbitId: orbitId)
    }

    private func sendGuideSignal(type: String, orbitId: String?) {
        var payload: [String: Any] = ["type": type]
        if let target = orbitId ?? activeGuideOrbitId { payload["orbit_id"] = target }
        if let step = activeGuideStep { payload["step_number"] = step }
        clearGuideWaiting()
        // A stale tap must never be replayed after a reconnect, so this is never queued.
        guard connected else { return }
        sendRawJSON(payload)
    }

    private func beginGuideWait(orbitId: String?, step: Int) {
        activeGuideOrbitId = orbitId
        activeGuideStep = step
        isGuideWaiting = true
        overlay.setGuideWaiting(true, stepNumber: step)
    }

    private func clearGuideWaiting(orbitId: String? = nil) {
        if let orbitId, let active = activeGuideOrbitId, orbitId != active { return }
        guard isGuideWaiting || activeGuideOrbitId != nil else { return }
        activeGuideOrbitId = nil
        activeGuideStep = nil
        isGuideWaiting = false
        overlay.endGuideStep()
    }

    // MARK: - Brain process

    /// `true` while the Brain we spawned is running and its PID still belongs to it.
    public var isBrainProcessAlive: Bool {
        guard let proc = brainProcess, proc.isRunning else { return false }
        guard let identity = brainIdentity else { return true }
        return ProcessIdentity.isAlive(matching: identity)
    }

    /// Stops the Brain unless its PID was recycled by some other process.
    private func terminateBrain(_ proc: Process) {
        guard proc.isRunning else { return }
        if let identity = brainIdentity, identity.pid == proc.processIdentifier, !ProcessIdentity.isAlive(matching: identity) {
            return
        }
        proc.terminate()
    }

    public func start() {
        isStopping = false
        restartAttempt = 0
        wsReconnectAttempt = 0
        restartWorkItem?.cancel()
        restartWorkItem = nil
        NativeExecutor.clearCancellation()
        chromeProfiles = AXInspector.discoverChromeProfiles()
        // Created hidden up front so their window IDs reach screen capture before the first frame.
        overlay.prepareWindows()
        launchBrainProcess()
    }

    /// Cleanly reloads the Python Brain subprocess so newly saved Keychain credentials take effect immediately.
    public func restart() {
        stop()
        statusText = "Restarting OxEarth engine…"
        start()
    }

    public func stop() {
        isStopping = true
        liveDuplexActive = false
        sessionGeneration &+= 1
        restartWorkItem?.cancel()
        restartWorkItem = nil
        NativeExecutor.requestCancellation()
        NativeExecutor.releaseAllHeld()
        cancellation.cancelAll(activeOrbitIds: orbits.filter(\.isActive).map(\.id))
        frameTimer?.invalidate()
        frameTimer = nil
        screenCapture.stop()
        stdoutPipe?.fileHandleForReading.readabilityHandler = nil
        stderrPipe?.fileHandleForReading.readabilityHandler = nil
        wsTask?.cancel(with: .goingAway, reason: nil)
        wsTask = nil
        lastWSURL = nil
        try? stdinPipe?.fileHandleForWriting.close()
        if let proc = brainProcess {
            proc.terminationHandler = nil
            terminateBrain(proc)
        }
        brainProcess = nil
        brainIdentity = nil
        connected = false
        pendingConfirmQueue.removeAll()
        approvedConfirmations.removeAll()
        clearGuideWaiting()
        overlay.clearConfirm()
        companionState = .idle
        overlay.updateStatus(state: .idle, label: "")
    }

    public func resolveRepoRoot() -> URL {
        Self.resolveBrainLaunchSpec().workingDirectory
    }

    /// Picks the engine to launch, in priority order:
    /// 1. `OXEARTH_REPO_ROOT` (developer override) → `<root>/.venv/bin/oxearth`
    /// 2. The standalone Python bundled in `OxEarth.app/Contents/Resources/brain` (no external Python needed)
    /// 3. A development checkout: `OxEarthRepoRoot` in Info.plist, an ancestor of the app, the current directory,
    ///    then `~/.oxearth`
    nonisolated public static func resolveBrainLaunchSpec(
        env: [String: String] = ProcessInfo.processInfo.environment,
        bundleResourceURL: URL? = Bundle.main.resourceURL,
        bundlePath: String = Bundle.main.bundlePath,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary,
        currentDirectory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> BrainLaunchSpec {
        let dataDirectory = homeDirectory.appendingPathComponent(".oxearth", isDirectory: true)

        if let envRoot = env["OXEARTH_REPO_ROOT"]?.trimmingCharacters(in: .whitespacesAndNewlines), !envRoot.isEmpty {
            return repoLaunchSpec(root: URL(fileURLWithPath: envRoot).standardizedFileURL.resolvingSymlinksInPath(), env: env)
        }

        if let brain = bundleResourceURL?.appendingPathComponent("brain", isDirectory: true) {
            let python = brain.appendingPathComponent("python/bin/python3")
            if isExecutable(python.path) {
                let flows = dataDirectory.appendingPathComponent("flows", isDirectory: true)
                return BrainLaunchSpec(
                    executable: python,
                    arguments: ["-I", "-m", "oxearth", "serve", "--port", "0", "--flows-dir", flows.path, "--exit-on-eof"],
                    workingDirectory: dataDirectory,
                    extraEnv: [
                        "PATH": prefixedPath("/opt/homebrew/bin:/usr/local/bin", env: env),
                        "PYTHONHOME": brain.appendingPathComponent("python").path,
                        "PYTHONPATH": brain.appendingPathComponent("site-packages").path,
                        "PYTHONDONTWRITEBYTECODE": "1",
                    ]
                )
            }
        }

        func hasVenvEngine(_ root: URL) -> Bool {
            isExecutable(root.appendingPathComponent(".venv/bin/oxearth").path)
        }
        if let plistRoot = (infoDictionary?["OxEarthRepoRoot"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !plistRoot.isEmpty {
            let candidate = URL(fileURLWithPath: plistRoot).standardizedFileURL.resolvingSymlinksInPath()
            if hasVenvEngine(candidate) { return repoLaunchSpec(root: candidate, env: env) }
        }
        var ancestor = URL(fileURLWithPath: bundlePath).resolvingSymlinksInPath()
        for _ in 0..<6 {
            ancestor = ancestor.deletingLastPathComponent()
            if hasVenvEngine(ancestor) { return repoLaunchSpec(root: ancestor, env: env) }
        }
        let cwd = currentDirectory.resolvingSymlinksInPath()
        if hasVenvEngine(cwd) { return repoLaunchSpec(root: cwd, env: env) }
        return repoLaunchSpec(root: dataDirectory, env: env)
    }

    nonisolated private static func repoLaunchSpec(root: URL, env: [String: String]) -> BrainLaunchSpec {
        let venvBin = root.appendingPathComponent(".venv/bin", isDirectory: true)
        return BrainLaunchSpec(
            executable: venvBin.appendingPathComponent("oxearth"),
            arguments: ["serve", "--port", "0", "--flows-dir", root.appendingPathComponent("flows").path, "--exit-on-eof"],
            workingDirectory: root,
            extraEnv: ["PATH": prefixedPath("\(venvBin.path):/opt/homebrew/bin:/usr/local/bin", env: env)]
        )
    }

    nonisolated private static func prefixedPath(_ prefix: String, env: [String: String]) -> String {
        let current = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        return current.isEmpty ? prefix : "\(prefix):\(current)"
    }

    /// Creates the Brain's working and flows directories (owner-only) when they do not exist yet.
    nonisolated public static func prepareLaunchDirectories(for spec: BrainLaunchSpec, fileManager: FileManager = .default) throws {
        let ownerOnly: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        for directory in [spec.workingDirectory, spec.flowsDirectory].compactMap({ $0 })
        where !fileManager.fileExists(atPath: directory.path) {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: ownerOnly)
        }
    }

    private func scheduleProcessRestart(reason: String) {
        guard !isStopping else { return }
        restartWorkItem?.cancel()
        restartAttempt += 1
        let backoff = min(30.0, pow(2.0, Double(min(restartAttempt - 1, 5))))
        let gen = sessionGeneration
        statusText = backoff <= 1.0
            ? "\(reason) — restarting…"
            : "\(reason) — restarting in \(Int(backoff))s…"
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.isStopping, self.sessionGeneration == gen else { return }
            self.launchBrainProcess()
        }
        restartWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + backoff, execute: item)
    }

    private func launchBrainProcess() {
        guard !isStopping else { return }
        sessionGeneration &+= 1
        let gen = sessionGeneration

        if let prev = brainProcess {
            prev.terminationHandler = nil
            terminateBrain(prev)
            brainProcess = nil
            brainIdentity = nil
        }
        stdoutPipe?.fileHandleForReading.readabilityHandler = nil
        stderrPipe?.fileHandleForReading.readabilityHandler = nil
        wsTask?.cancel(with: .goingAway, reason: nil)
        wsTask = nil
        lastWSURL = nil
        wsReconnectAttempt = 0

        let spec = Self.resolveBrainLaunchSpec()
        guard FileManager.default.isExecutableFile(atPath: spec.executable.path) else {
            statusText = "OxEarth engine not found at \(spec.executable.path)"
            return
        }
        do {
            try Self.prepareLaunchDirectories(for: spec)
        } catch {
            statusText = "Couldn't create the OxEarth data folder: \(error.localizedDescription)"
            return
        }

        let token = OwnerProof.randomHex(bytes: 32)
        self.ownerToken = token

        let proc = Process()
        proc.executableURL = spec.executable
        proc.currentDirectoryURL = spec.workingDirectory
        proc.arguments = spec.arguments

        var env = ProcessInfo.processInfo.environment
        env.merge(spec.extraEnv) { _, resolved in resolved }
        env["OXEARTH_OWNER_TOKEN"] = token
        if let kcKey = KeychainStore.load(account: "LLM_API_KEY"), !kcKey.isEmpty {
            env["LLM_API_KEY"] = kcKey
        }
        if let kcUrl = KeychainStore.load(account: "LLM_BASE_URL"), !kcUrl.isEmpty {
            env["LLM_BASE_URL"] = kcUrl
        }
        if let kcModel = KeychainStore.load(account: "LLM_MODEL"), !kcModel.isEmpty {
            env["LLM_MODEL"] = kcModel
        }
        // The provider only applies to the Base URL it was saved for; otherwise the Brain infers it from the URL.
        if let kcProvider = KeychainStore.load(account: OxPreferences.llmProviderAccount), !kcProvider.isEmpty,
           let savedFor = KeychainStore.load(account: OxPreferences.llmProviderBaseURLAccount),
           savedFor == KeychainStore.load(account: "LLM_BASE_URL") {
            env["LLM_PROVIDER"] = kcProvider
        }
        env.merge(OxPreferences.sttEnvironment()) { _, chosen in chosen }
        proc.environment = env

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        // Retain all Pipes on self so ARC never closes stdout (prevents SIGPIPE!)
        self.stdinPipe = inPipe
        self.stdoutPipe = outPipe
        self.stderrPipe = errPipe
        self.brainProcess = proc

        let outLineBuffer = PipeLineBuffer()
        let errLineBuffer = PipeLineBuffer()

        self.didConnectReady = false
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            // Buffer stdout until '\n' so chunked reads never truncate OXEARTH_BRAIN_READY URLs!
            let lines = outLineBuffer.appendAndExtractLines(data)
            for line in lines {
                guard let range = line.range(of: "OXEARTH_BRAIN_READY ") else { continue }
                let wsURL = String(line[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if wsURL.hasPrefix("ws://127.0.0.1:") {
                    Task { @MainActor in
                        guard let self, !self.isStopping, self.sessionGeneration == gen, !self.didConnectReady else { return }
                        self.didConnectReady = true
                        self.lastWSURL = wsURL
                        self.connectWebSocket(urlString: wsURL, generation: gen)
                    }
                    break
                }
            }
        }
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            _ = errLineBuffer.appendAndExtractLines(data)
        }
        proc.terminationHandler = { [weak self] p in
            let lastErr = errLineBuffer.flushRemainingLine()
            Task { @MainActor in
                guard let self, !self.isStopping, self.sessionGeneration == gen else { return }
                self.connected = false
                self.frameTimer?.invalidate()
                self.frameTimer = nil
                self.screenCapture.stop()
                self.wsTask?.cancel(with: .goingAway, reason: nil)
                self.wsTask = nil
                let reason = lastErr.isEmpty
                    ? "OxEarth engine stopped (\(p.terminationStatus))"
                    : "OxEarth engine stopped (\(p.terminationStatus)): \(lastErr)"
                self.resetAfterConnectionLoss(state: .error, label: "OxEarth engine stopped")
                self.scheduleProcessRestart(reason: reason)
            }
        }

        do {
            try proc.run()
            self.brainIdentity = ProcessIdentity(pid: proc.processIdentifier)
        } catch {
            resetAfterConnectionLoss(state: .error, label: "OxEarth engine could not start")
            scheduleProcessRestart(reason: "Couldn't start the OxEarth engine: \(error.localizedDescription)")
        }
    }

    /// Clears every transient UI/cancellation artifact left behind when the engine connection drops, so no orbit,
    /// confirmation, or overlay orb stays stuck on screen.
    private func resetAfterConnectionLoss(state: CompanionState, label: String) {
        liveDuplexActive = false
        NativeExecutor.releaseAllHeld()
        let active = orbits.filter(\.isActive)
        if !active.isEmpty {
            NativeExecutor.requestCancellation()
            cancellation.cancelAll(activeOrbitIds: active.map(\.id))
            for o in active {
                finalizeLocalOrbit(id: o.id, ok: false, summary: "Connection lost", answer: nil, elapsedMs: o.elapsedMs)
            }
        }
        pendingConfirmQueue.removeAll()
        approvedConfirmations.removeAll()
        clearGuideWaiting()
        overlay.clearConfirm()
        pendingOutgoing.removeAll { msg in
            let t = msg["type"] as? String
            return t == "task.run" || t == "confirm.response"
        }
        companionState = state
        overlay.updateStatus(state: state, label: label)
    }

    /// Tears down a connection that failed verification and relaunches the engine with a fresh owner token and capped backoff.
    private func dropConnectionAndRestart(reason: String) {
        guard !isStopping else { return }
        sessionGeneration &+= 1
        connected = false
        frameTimer?.invalidate()
        frameTimer = nil
        screenCapture.stop()
        stdoutPipe?.fileHandleForReading.readabilityHandler = nil
        stderrPipe?.fileHandleForReading.readabilityHandler = nil
        wsTask?.cancel(with: .goingAway, reason: nil)
        wsTask = nil
        lastWSURL = nil
        if let proc = brainProcess {
            proc.terminationHandler = nil
            terminateBrain(proc)
        }
        brainProcess = nil
        brainIdentity = nil
        resetAfterConnectionLoss(state: .error, label: reason)
        scheduleProcessRestart(reason: reason)
    }

    private func connectWebSocket(urlString: String, generation gen: UInt64) {
        guard !isStopping, sessionGeneration == gen, let url = URL(string: urlString) else { return }
        wsTask?.cancel(with: .goingAway, reason: nil)
        let task = URLSession.shared.webSocketTask(with: url)
        self.wsTask = task
        task.resume()

        let nonce = OwnerProof.randomHex(bytes: 16)
        let proof = OwnerProof.compute(token: ownerToken, role: "client", nonce: nonce)
        sendRawJSON([
            "type": "session.hello",
            "protocol_version": 2,
            "client_nonce": nonce,
            "owner_proof": proof,
            "os": "macOS",
            "mode": mode.rawValue,
            "profiles": chromeProfiles.map { $0.toDictionary() },
        ])
        receiveLoop(expectedNonce: nonce, generation: gen)
    }

    private func receiveLoop(expectedNonce: String, generation gen: UInt64) {
        wsTask?.receive { [weak self] result in
            Task { @MainActor in
                guard let self, self.sessionGeneration == gen else { return }
                switch result {
                case .success(.string(let text)):
                    self.handleIncoming(text, expectedNonce: expectedNonce)
                    if self.sessionGeneration == gen && !self.isStopping {
                        self.receiveLoop(expectedNonce: expectedNonce, generation: gen)
                    }
                case .failure:
                    self.connected = false
                    self.frameTimer?.invalidate()
                    self.frameTimer = nil
                    self.screenCapture.stop()
                    self.wsTask = nil
                    guard !self.isStopping else { return }
                    self.resetAfterConnectionLoss(state: .idle, label: "")
                    // Reconnect cleanly if the engine process is still healthy; otherwise restart with capped backoff!
                    if self.isBrainProcessAlive, let wsURL = self.lastWSURL, self.wsReconnectAttempt < 2 {
                        self.wsReconnectAttempt += 1
                        let delay = Double(self.wsReconnectAttempt) * 1.0
                        self.statusText = "Reconnecting to the OxEarth engine…"
                        let item = DispatchWorkItem { [weak self] in
                            guard let self, !self.isStopping, self.sessionGeneration == gen else { return }
                            self.connectWebSocket(urlString: wsURL, generation: gen)
                        }
                        self.restartWorkItem?.cancel()
                        self.restartWorkItem = item
                        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
                    } else {
                        self.scheduleProcessRestart(reason: "OxEarth engine disconnected")
                    }
                default:
                    if self.sessionGeneration == gen && !self.isStopping {
                        self.receiveLoop(expectedNonce: expectedNonce, generation: gen)
                    }
                }
            }
        }
    }

    private func handleIncoming(_ raw: String, expectedNonce: String) {
        guard let data = raw.data(using: .utf8),
              let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = msg["type"] as? String else { return }

        // Strict mutual-HMAC auth state machine: reject ANY non-session.ready message before connected == true!
        if !connected {
            guard type == "session.ready" else {
                dropConnectionAndRestart(reason: "Connection could not be verified")
                return
            }
            let brainProof = (msg["brain_proof"] as? String) ?? ""
            guard OwnerProof.verify(token: ownerToken, role: "brain", nonce: expectedNonce, proof: brainProof) else {
                dropConnectionAndRestart(reason: "Connection could not be verified")
                return
            }
            connected = true
            restartAttempt = 0
            wsReconnectAttempt = 0
            modelName = (msg["model"] as? String) ?? ""
            llmConfigured = (msg["llm_configured"] as? Bool) ?? false
            statusText = llmConfigured ? "Connected · \(modelName)" : "Connected · no AI model set up yet"
            companionState = .idle
            overlay.updateStatus(state: .idle, label: "")
            parseFlowsAndLedger(msg)
            parseOrbitsAndWatchers(msg)
            startFrameStreaming()
            flushPendingOutgoing()
            return
        }

        if type == "session.ready" {
            dropConnectionAndRestart(reason: "Connection could not be verified")
            return
        }

        switch type {
        case "state.update", "status":
            let rawState = (msg["state"] as? String) ?? (msg["status"] as? String) ?? "idle"
            let st = CompanionState(rawValue: rawState) ?? .idle
            let lbl = (msg["label"] as? String) ?? (msg["message"] as? String) ?? ""
            companionState = st
            if !lbl.isEmpty { statusText = lbl }
            overlay.updateStatus(state: st, label: lbl)
            if let answer = msg["answer"] as? String, !answer.isEmpty {
                lastAnswer = answer
            }

        case "orbit.update":
            parseOrbitUpdate(msg)

        case "watch.update":
            parseWatchUpdate(msg)

        case "action.dispatch":
            handleActionDispatch(msg)

        case "confirm.request":
            let cid = (msg["confirm_id"] as? String) ?? ""
            let nonce = (msg["ticket_nonce"] as? String) ?? ""
            let cmd = (msg["command"] as? String) ?? ""
            let summary = (msg["action_summary"] as? String) ?? cmd
            let intent = (msg["intent"] as? String) ?? cmd
            let reason = (msg["reason"] as? String) ?? "Confirm irreversible action"
            let ttl = (msg["ttl_s"] as? Int) ?? 30
            var box: RectBox? = nil
            if let tf = msg["target_frame"] as? [String: Any],
               let x = (tf["x"] as? NSNumber)?.doubleValue,
               let y = (tf["y"] as? NSNumber)?.doubleValue,
               let w = (tf["w"] as? NSNumber)?.doubleValue,
               let h = (tf["h"] as? NSNumber)?.doubleValue {
                box = RectBox(x: x, y: y, w: w, h: h)
            }
            let orbitId = (msg["orbit_id"] as? String) ?? activeLocalOrbitId
            guard !pendingConfirmQueue.contains(where: { $0.confirmId == cid }) else { return }
            let pending = PendingConfirmation(
                confirmId: cid,
                ticketNonce: nonce,
                command: cmd,
                actionSummary: summary,
                intent: intent,
                reason: reason,
                targetFrame: box,
                ttlSeconds: ttl,
                orbitId: orbitId
            )
            pendingConfirmQueue.append(pending)
            companionState = .confirm
            if pendingConfirmQueue.count == 1 {
                overlay.showConfirm(pending)
            }

        case "task.done":
            let orbitId = (msg["orbit_id"] as? String) ?? (msg["task_id"] as? String) ?? activeLocalOrbitId
            let ok = (msg["ok"] as? Bool) ?? true
            let summary = (msg["summary"] as? String) ?? ""
            let answer = (msg["answer"] as? String) ?? ""
            let ms = (msg["elapsed_ms"] as? Int) ?? 0
            let calls = (msg["llm_calls"] as? Int) ?? 0
            let meta = "\(String(format: "%.1f", Double(ms) / 1000.0)) s · \(calls) \(calls == 1 ? "call" : "calls")"
            lastSummary = summary.isEmpty ? meta : "\(summary) (\(meta))"
            lastTaskOK = ok
            let resolvedAnswer = !answer.isEmpty ? answer : (ok ? summary : "")
            if !resolvedAnswer.isEmpty {
                lastAnswer = resolvedAnswer
            }
            canPinLastTask = (msg["can_pin"] as? Bool) ?? false
            if let rawClocks = msg["clocks"],
               let cData = try? JSONSerialization.data(withJSONObject: rawClocks),
               let decodedClocks = try? JSONDecoder().decode(SixClocks.self, from: cData) {
                lastClocks = decodedClocks
            }
            if let oid = orbitId {
                finalizeLocalOrbit(
                    id: oid,
                    ok: ok,
                    summary: summary,
                    answer: resolvedAnswer.isEmpty ? nil : resolvedAnswer,
                    elapsedMs: ms
                )
            }
            clearGuideWaiting(orbitId: orbitId)
            approvedConfirmations.removeAll { $0.orbitId == orbitId }
            if activeOrbitCount == 0 {
                companionState = ok ? .done : .error
            }
            let stepsCount = (msg["steps_count"] as? Int) ?? 0
            if !resolvedAnswer.isEmpty || !ok {
                onAnswerReady?(ok, resolvedAnswer.isEmpty ? summary : resolvedAnswer, stepsCount)
            }

        case "workflow.list_result":
            parseFlowsAndLedger(msg)

        case "live.status":
            liveDuplexActive = (msg["active"] as? Bool) ?? false
            if let err = msg["error"] as? String, !err.isEmpty {
                statusText = err
            }

        case "live.flush":
            onLiveFlush?()

        case "live.audio_out":
            if let b64 = msg["pcm_b64"] as? String, let pcm = Data(base64Encoded: b64) {
                let rate = (msg["sample_rate"] as? Int) ?? 24_000
                onLiveAudioOut?(pcm, rate)
            }

        case "live.text":
            if let txt = msg["text"] as? String, !txt.isEmpty {
                lastAnswer = txt
                statusText = txt
                overlay.updateStatus(state: .working, label: txt)
            }

        case "voice.transcript":
            if let txt = msg["text"] as? String, !txt.isEmpty {
                let spec = (msg["speculative"] as? Bool) ?? false
                onVoiceTranscript?(txt, spec)
            }

        case "error":
            let err = (msg["message"] as? String) ?? "Unknown error"
            statusText = err
            companionState = .error
            overlay.updateStatus(state: .error, label: err)

        default:
            break
        }
    }

    private func handleActionDispatch(_ msg: [String: Any]) {
        let aid = (msg["action_id"] as? String) ?? ""
        let orbitId = (msg["orbit_id"] as? String) ?? activeLocalOrbitId
        let cmd = (msg["command"] as? String) ?? ""
        let args = (msg["args"] as? [String: Any]) ?? [:]
        let intent = (msg["intent"] as? String) ?? cmd
        let runMode = OxMode(rawValue: (msg["mode"] as? String) ?? mode.rawValue) ?? mode
        let expectedHash = msg["expected_frame_hash"] as? String
        var tFrame: RectBox? = nil
        if let tf = msg["target_frame"] as? [String: Any],
           let x = (tf["x"] as? NSNumber)?.doubleValue,
           let y = (tf["y"] as? NSNumber)?.doubleValue,
           let w = (tf["w"] as? NSNumber)?.doubleValue,
           let h = (tf["h"] as? NSNumber)?.doubleValue {
            tFrame = RectBox(x: x, y: y, w: w, h: h)
        }

        // Reject stale action dispatches for an already-cancelled orbit immediately —
        // EXCEPT `release_input`, which MUST always run so no held key/mouse button stays stuck.
        if cmd != "release_input" && cancellation.isOrbitCancelled(orbitId) {
            var cancelPayload: [String: Any] = [
                "type": "action.result",
                "action_id": aid,
                "ok": false,
                "verified": false,
                "detail": "Cancelled by user",
            ]
            if let oid = orbitId { cancelPayload["orbit_id"] = oid }
            sendJSON(cancelPayload)
            return
        }

        NativeExecutor.clearCancellation()
        let dispatchEpoch = cancellation.currentEpoch()

        companionState = .working
        overlay.updateStatus(state: .working, label: intent)
        let stepStarted = ProcessInfo.processInfo.systemUptime
        let stepId = aid.isEmpty ? String(UUID().uuidString.prefix(8)).lowercased() : aid
        if let oid = orbitId {
            recordLocalStep(orbitId: oid, step: OrbitStepSummary(id: stepId, label: intent, command: cmd, status: "running", elapsedMs: 0))
        }

        let snapCopy = latestSnapshot
        let profilesCopy = chromeProfiles
        let privateAppsCopy = OxPreferences.privateApps
        let tracker = cancellation

        // Only a real Confirm Pill approval may carry `confirm_id` / `confirmed`, which switches on strict frame-hash binding.
        let explicitConfirmId = (msg["confirm_id"] as? String) ?? (args["confirm_id"] as? String)
        let approval = takeApproval(confirmId: explicitConfirmId, command: cmd, orbitId: orbitId, expectedHash: expectedHash)
        let execArgs = BrainBridge.executionArguments(
            command: cmd,
            args: args,
            targetFrame: tFrame,
            approval: approval.map { ($0.confirmId, true) }
        )

        // A Guide step stays up, with its Next Step / Done pill, until the user moves on.
        let guideStep = ((msg["step_number"] as? NSNumber) ?? (args["step_number"] as? NSNumber))?.intValue
        if runMode == .guide, cmd == "annotate", let guideStep {
            beginGuideWait(orbitId: orbitId, step: guideStep)
        }
        let showLabelCard = runMode == .guide || runMode == .dryRun || cmd == "annotate"
        let needSnapshot = (msg["need_snapshot"] as? Bool) ?? true

        // High-resolution native Retina crop for `inspect X Y W H` (strictly enforces privateApps & SecureFieldMask).
        if cmd == "inspect" {
            let x = (execArgs["x"] as? NSNumber)?.doubleValue ?? 0
            let y = (execArgs["y"] as? NSNumber)?.doubleValue ?? 0
            let w = (execArgs["w"] as? NSNumber)?.doubleValue ?? 320
            let h = (execArgs["h"] as? NSNumber)?.doubleValue ?? 240
            let rect = CGRect(x: x, y: y, width: max(16, w), height: max(16, h))
            Task { [weak self] in
                guard let self else { return }
                let frontBefore = await MainActor.run { NSWorkspace.shared.frontmostApplication }
                let blockedBefore = OxPreferences.isPrivateApp(
                    bundleID: frontBefore?.bundleIdentifier ?? "",
                    name: frontBefore?.localizedName ?? "",
                    in: privateAppsCopy
                )
                let crop = blockedBefore ? nil : await self.screenCapture.captureRegionCropJPEG(rect: rect)
                let frontAfter = await MainActor.run { NSWorkspace.shared.frontmostApplication }
                let blockedAfter = OxPreferences.isPrivateApp(
                    bundleID: frontAfter?.bundleIdentifier ?? "",
                    name: frontAfter?.localizedName ?? "",
                    in: privateAppsCopy
                )
                let safeCrop = (blockedBefore || blockedAfter) ? nil : crop
                let stepMs = max(1, Int((ProcessInfo.processInfo.systemUptime - stepStarted) * 1000.0))
                await MainActor.run {
                    let detail: String
                    if blockedBefore || blockedAfter {
                        detail = "Blocked: inspect is disabled on private apps"
                    } else if let safeCrop {
                        detail = "Captured Retina crop (\(safeCrop.width)x\(safeCrop.height))"
                    } else {
                        detail = "Could not capture inspect crop"
                    }
                    var payload: [String: Any] = [
                        "type": "action.result",
                        "action_id": aid,
                        "ok": safeCrop != nil,
                        "verified": safeCrop != nil,
                        "detail": detail,
                    ]
                    if let safeCrop {
                        payload["crop_jpeg_b64"] = safeCrop.jpegBase64
                        payload["crop_rect"] = safeCrop.cropRect.toDictionary()
                        payload["crop_width"] = safeCrop.width
                        payload["crop_height"] = safeCrop.height
                    }
                    if let oid = orbitId {
                        payload["orbit_id"] = oid
                        self.recordLocalStep(
                            orbitId: oid,
                            step: OrbitStepSummary(
                                id: stepId, label: intent, command: cmd,
                                status: safeCrop != nil ? "verified" : "failed",
                                elapsedMs: stepMs, verified: safeCrop != nil
                            )
                        )
                    }
                    self.sendJSON(payload)
                }
            }
            return
        }

        // Non-blocking native execution on userInteractive actionQueue + 0 ms hot RAM frame read!
        actionQueue.async { [weak self] in
            let isCancelledCheck: () -> Bool = {
                tracker.isCancelled(orbitId: orbitId, sinceEpoch: dispatchEpoch)
            }
            let eraseTarget = execArgs["target_id"] as? String
            let appendOverlay = cmd == "annotate" && runMode != .guide
            let res = NativeExecutor.execute(
                command: cmd,
                args: execArgs,
                mode: runMode,
                snapshot: snapCopy,
                targetFrame: tFrame,
                expectedFrameHash: expectedHash,
                isCancelled: isCancelledCheck
            ) { pt, box, lbl, shape, fromPt in
                Task { @MainActor in
                    self?.overlay.showTarget(
                        point: pt, box: box, label: lbl, shape: shape, fromPoint: fromPt,
                        stepNumber: guideStep, showLabelCard: showLabelCard,
                        eraseTargetId: eraseTarget, append: appendOverlay
                    )
                }
            }
            // Fast batch path: intermediate strokes/drags/queued steps skip the 50ms sleep,
            // full AX tree crawl (~250ms), and 320ms fresh-frame wait so batches finish in milliseconds!
            // Never mark uninspected actions as verified; post-batch refresh observes the actual result.
            if !needSnapshot {
                let stepMs = max(1, Int((ProcessInfo.processInfo.systemUptime - stepStarted) * 1000.0))
                Task {
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        let verified = res.ok && res.verifiedValue != nil && res.detail.contains("verified")
                        if let oid = orbitId {
                            self.recordLocalStep(
                                orbitId: oid,
                                step: OrbitStepSummary(
                                    id: stepId,
                                    label: intent,
                                    command: cmd,
                                    status: res.ok ? (verified ? "verified" : "done") : "failed",
                                    elapsedMs: stepMs,
                                    verified: verified,
                                    verifiedValue: res.verifiedValue
                                )
                            )
                        }
                        var payload: [String: Any] = [
                            "type": "action.result",
                            "action_id": aid,
                            "ok": res.ok,
                            "verified": verified,
                            "detail": res.detail,
                        ]
                        if let v = res.verifiedValue {
                            payload["verified_value"] = v
                        }
                        if let oid = orbitId {
                            payload["orbit_id"] = oid
                        }
                        self.sendJSON(payload)
                    }
                }
                return
            }

            // Fast local UI settle; the fresh-frame wait below covers anything slower.
            let forceRefresh = cmd == "wait" && ((args["refresh"] as? Bool) == true)
            if cmd != "open_app" && cmd != "open_chrome" && !forceRefresh && !isCancelledCheck() {
                usleep(50_000)
            }
            let stepMs = max(1, Int((ProcessInfo.processInfo.systemUptime - stepStarted) * 1000.0))
            let postSnap = AXInspector.captureFrontApp()
            // Only mutating actions (or explicit post-batch refresh) can change the screen.
            let mutatesScreen = forceRefresh || (runMode != .dryRun && runMode != .guide && !["wait", "annotate"].contains(cmd))
            Task {
                let jpeg: CapturedFrame?
                if postSnap.secureFieldHeld {
                    jpeg = nil
                } else if mutatesScreen {
                    // Never hand the Brain a stale pre-action screenshot: wait for a stream frame captured after the action began.
                    jpeg = await self?.screenCapture.captureFreshFrame(after: stepStarted, timeoutMs: 320)
                } else {
                    jpeg = await self?.screenCapture.captureHotOrFallback()
                }
                // Only attach `dirty_rect` if the frame was captured strictly AFTER action dispatch started!
                let freshDirtyRect: RectBox? = (jpeg != nil && jpeg!.capturedAt > stepStarted) ? jpeg?.dirtyRect : nil
                let encodedSnap = BrainBridge.encodeSnapshot(
                    postSnap,
                    frame: jpeg,
                    dirtyRect: freshDirtyRect,
                    profiles: profilesCopy,
                    useFrameDirtyFallback: false,
                    privateApps: privateAppsCopy
                )
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    if postSnap.frameHash != "no-ax" {
                        self.latestSnapshot = postSnap
                    }
                    let verified = res.ok && res.verifiedValue != nil && res.detail.contains("verified")
                    if let oid = orbitId {
                        self.recordLocalStep(
                            orbitId: oid,
                            step: OrbitStepSummary(
                                id: stepId,
                                label: intent,
                                command: cmd,
                                status: res.ok ? (verified ? "verified" : "done") : "failed",
                                elapsedMs: stepMs,
                                verified: verified,
                                verifiedValue: res.verifiedValue
                            )
                        )
                    }
                    var payload: [String: Any] = [
                        "type": "action.result",
                        "action_id": aid,
                        "ok": res.ok,
                        "verified": verified,
                        "detail": res.detail,
                        "snapshot": encodedSnap,
                    ]
                    if let v = res.verifiedValue {
                        payload["verified_value"] = v
                    }
                    if let oid = orbitId {
                        payload["orbit_id"] = oid
                    }
                    self.sendJSON(payload)
                }
            }
        }
    }

    private func parseOrbitUpdate(_ msg: [String: Any]) {
        defer { reconcileGuideWait() }
        if let rawList = msg["orbits"],
           let d = try? JSONSerialization.data(withJSONObject: rawList),
           let decoded = try? JSONDecoder().decode([OrbitSummary].self, from: d) {
            self.orbits = decoded
            return
        }
        let targetObj = msg["orbit"] ?? msg
        if let d = try? JSONSerialization.data(withJSONObject: targetObj),
           let single = try? JSONDecoder().decode(OrbitSummary.self, from: d) {
            upsertOrbit(single)
        }
    }

    /// A Guide pill must not outlive its orbit (stopped, failed or finished from the Brain's side).
    private func reconcileGuideWait() {
        guard let guideOrbit = activeGuideOrbitId else { return }
        if let orbit = orbits.first(where: { $0.id == guideOrbit }), !orbit.isActive {
            clearGuideWaiting()
        }
    }

    private func parseWatchUpdate(_ msg: [String: Any]) {
        if let rawList = msg["watchers"],
           let d = try? JSONSerialization.data(withJSONObject: rawList),
           let decoded = try? JSONDecoder().decode([WatcherSummary].self, from: d) {
            self.watchers = decoded
            return
        }
        let targetObj = msg["watcher"] ?? msg
        if let d = try? JSONSerialization.data(withJSONObject: targetObj),
           let single = try? JSONDecoder().decode(WatcherSummary.self, from: d) {
            if let idx = watchers.firstIndex(where: { $0.id == single.id }) {
                watchers[idx] = single
            } else {
                watchers.insert(single, at: 0)
            }
        }
    }

    private func parseOrbitsAndWatchers(_ msg: [String: Any]) {
        if msg["orbits"] != nil { parseOrbitUpdate(msg) }
        if msg["watchers"] != nil { parseWatchUpdate(msg) }
    }

    private func upsertOrbit(_ orbit: OrbitSummary) {
        if let idx = orbits.firstIndex(where: { $0.id == orbit.id }) {
            orbits[idx] = orbit
        } else {
            orbits.insert(orbit, at: 0)
            if orbits.count > 8 { orbits = Array(orbits.prefix(8)) }
        }
        if let ans = orbit.answer, !ans.isEmpty {
            lastAnswer = ans
        }
    }

    private func recordLocalStep(orbitId: String, step: OrbitStepSummary) {
        guard let idx = orbits.firstIndex(where: { $0.id == orbitId }) else { return }
        let cur = orbits[idx]
        var steps = cur.steps
        if let sIdx = steps.firstIndex(where: { $0.id == step.id }) {
            steps[sIdx] = step
        } else {
            steps.append(step)
        }
        let elapsed = max(cur.elapsedMs, Int((ProcessInfo.processInfo.systemUptime - localOrbitStartTime) * 1000.0))
        orbits[idx] = OrbitSummary(
            id: cur.id,
            prompt: cur.prompt,
            lane: cur.lane,
            mode: cur.mode,
            state: "working",
            statusText: step.label,
            elapsedMs: elapsed,
            steps: steps,
            answer: cur.answer,
            clocks: cur.clocks
        )
    }

    private func finalizeLocalOrbit(id: String, ok: Bool, summary: String, answer: String?, elapsedMs: Int) {
        guard let idx = orbits.firstIndex(where: { $0.id == id }) else { return }
        let cur = orbits[idx]
        orbits[idx] = OrbitSummary(
            id: cur.id,
            prompt: cur.prompt,
            lane: cur.lane,
            mode: cur.mode,
            state: ok ? "done" : "error",
            statusText: summary,
            elapsedMs: elapsedMs > 0 ? elapsedMs : cur.elapsedMs,
            steps: cur.steps,
            answer: answer ?? cur.answer,
            clocks: lastClocks ?? cur.clocks
        )
    }

    private func parseFlowsAndLedger(_ msg: [String: Any]) {
        if let rawFlows = msg["flows"],
           let jsonData = try? JSONSerialization.data(withJSONObject: rawFlows),
           let decoded = try? JSONDecoder().decode([WorkflowSummary].self, from: jsonData) {
            self.flows = decoded
        }
        if let ledger = msg["ledger"] as? [String: Any] {
            self.zeroReplays = (ledger["zero_llm_replays"] as? Int) ?? (ledger["total_replays"] as? Int) ?? 0
            self.callsAvoided = (ledger["llm_calls_avoided_est"] as? Int) ?? (ledger["llm_calls_avoided"] as? Int) ?? 0
        }
    }

    nonisolated static func encodeSnapshot(
        _ snap: LiveSnapshot,
        frame: CapturedFrame? = nil,
        dirtyRect: RectBox? = nil,
        profiles: [ChromeProfileInfo] = [],
        useFrameDirtyFallback: Bool = true,
        privacyReason: String? = nil,
        privateApps: [String] = []
    ) -> [String: Any] {
        // A private app is reported as a privacy hold: no screenshot, no controls, and not even its name.
        if OxPreferences.isPrivateApp(bundleID: snap.bundleID, name: snap.frontApp, in: privateApps) {
            return [
                "type": "frame.update",
                "frame_hash": "secure-held",
                "table_id": snap.tableId,
                "bundle_id": "",
                "screen_width": snap.screenWidth,
                "screen_height": snap.screenHeight,
                "secure_field_held": true,
                "masked_rect_count": 0,
                "privacy_kind": "privateApp",
                "privacy_reason": "A private app is in front",
                "elements": [],
            ]
        }
        let encodedEls: [[String: Any]] = snap.elements.map { el in
            var dict: [String: Any] = [
                "id": el.id,
                "role": el.role,
                "name": el.name,
                "title": el.title,
            ]
            if let f = el.frame {
                dict["frame"] = f.toDictionary()
            }
            if let v = el.value, !v.isEmpty {
                dict["value"] = v
            }
            return dict
        }
        let shipsFrame = frame != nil && !snap.secureFieldHeld
        let maskedCount = shipsFrame ? (frame?.maskedRectCount ?? 0) : 0
        let privacyKind: String
        if let frame, shipsFrame {
            privacyKind = frame.privacyKind
        } else {
            privacyKind = snap.secureFieldHeld ? PrivacyHoldKind.unreadableFocus.rawValue : PrivacyHoldKind.none.rawValue
        }
        var out: [String: Any] = [
            "type": "frame.update",
            "frame_hash": snap.frameHash,
            "table_id": snap.tableId,
            "front_app": snap.frontApp,
            "bundle_id": snap.bundleID,
            "window_title": snap.windowTitle,
            "active_url": snap.activeURL,
            "screen_width": snap.screenWidth,
            "screen_height": snap.screenHeight,
            "secure_field_held": snap.secureFieldHeld,
            "masked_rect_count": maskedCount,
            "privacy_kind": privacyKind,
            "privacy_reason": privacyReason ?? (snap.secureFieldHeld ? "Secure field focused" : (maskedCount > 0 ? "Sensitive regions masked" : "")),
            "elements": encodedEls,
        ]
        if !profiles.isEmpty {
            out["profiles"] = profiles.map { $0.toDictionary() }
        }
        if let f = frame, !snap.secureFieldHeld {
            out["jpeg_b64"] = f.jpegBase64
            out["image_width"] = f.imageWidth
            out["image_height"] = f.imageHeight
            // The screenshot may come from a secondary display: ship its origin and logical size so pixels map to the right screen.
            out["display_origin_x"] = f.displayOriginX
            out["display_origin_y"] = f.displayOriginY
            out["screen_width"] = f.logicalWidth
            out["screen_height"] = f.logicalHeight
        }
        let effectiveDirty = useFrameDirtyFallback ? (dirtyRect ?? frame?.dirtyRect) : dirtyRect
        if let dirty = effectiveDirty, !snap.secureFieldHeld {
            out["dirty_rect"] = dirty.toDictionary()
        }
        return out
    }

    private func startFrameStreaming() {
        screenCapture.start()
        frameTimer?.invalidate()
        frameTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.connected else { return }
                if !self.screenCapture.isRunning && ScreenCaptureEngine.hasScreenRecordingPermission() {
                    self.screenCapture.start()
                }
                if self.activeOrbitCount == 0 {
                    self.pushSnapshot(includeScreenshot: false)
                }
            }
        }
        pushSnapshot(includeScreenshot: false)
    }

    /// Returns `true` only when the frame was actually accepted for sending (not dropped by an in-flight snapshot).
    /// Decouples fast pixel delivery from 200ms+ AX crawls by reusing the cached AX snapshot for up to 450 ms
    /// while the frontmost app PID has not changed.
    @discardableResult
    private func pushContinuousFrame(_ frame: CapturedFrame, dirtyRect: RectBox?) -> Bool {
        guard connected, !snapshotInFlight else { return false }
        snapshotInFlight = true
        let profilesCopy = chromeProfiles
        let privateAppsCopy = OxPreferences.privateApps
        let cachedSnap = latestSnapshot
        let now = ProcessInfo.processInfo.systemUptime
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        let canReuseAX = activeOrbitCount > 0
            && cachedSnap.frameHash != "no-ax"
            && !cachedSnap.secureFieldHeld
            && cachedSnap.pid > 0
            && cachedSnap.pid == frontPID
            && (now - lastAXCaptureAt) < 0.45
        captureQueue.async { [weak self] in
            let snap: LiveSnapshot
            let refreshedAX: Bool
            if canReuseAX {
                let priv = SecureFieldMask.evaluateSynchronously()
                let liveTitle = AXInspector.quickWindowTitle(pid: frontPID)
                let titleMatches = (liveTitle != nil && liveTitle == cachedSnap.windowTitle)
                if priv.blocked || !titleMatches {
                    snap = AXInspector.captureFrontApp()
                    refreshedAX = true
                } else {
                    snap = cachedSnap
                    refreshedAX = false
                }
            } else {
                snap = AXInspector.captureFrontApp()
                refreshedAX = true
            }
            let payload = BrainBridge.encodeSnapshot(
                snap,
                frame: snap.secureFieldHeld ? nil : frame,
                dirtyRect: snap.secureFieldHeld ? nil : dirtyRect,
                profiles: profilesCopy,
                privateApps: privateAppsCopy
            )
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.snapshotInFlight = false
                if refreshedAX && snap.frameHash != "no-ax" {
                    self.latestSnapshot = snap
                    self.lastAXCaptureAt = ProcessInfo.processInfo.systemUptime
                }
                self.sendJSON(payload)
            }
        }
        return true
    }

    public func pushSnapshot(includeScreenshot: Bool = false, completion: (() -> Void)? = nil) {
        guard connected else { completion?(); return }
        if snapshotInFlight && completion == nil { return }
        snapshotInFlight = true
        let profilesCopy = chromeProfiles
        let privateAppsCopy = OxPreferences.privateApps
        let heldReason = privacyHeldReason
        captureQueue.async { [weak self] in
            let snap = AXInspector.captureFrontApp()
            Task {
                let jpeg: CapturedFrame? = (includeScreenshot && !snap.secureFieldHeld)
                    ? await self?.screenCapture.captureHotOrFallback()
                    : nil
                let payload = BrainBridge.encodeSnapshot(
                    snap,
                    frame: jpeg,
                    dirtyRect: jpeg?.dirtyRect,
                    profiles: profilesCopy,
                    privacyReason: heldReason,
                    privateApps: privateAppsCopy
                )
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.snapshotInFlight = false
                    if !snap.secureFieldHeld {
                        let priv = SecureFieldMask.evaluateSynchronously()
                        if !priv.blocked || priv.missingPermission {
                            self.privacyHeldReason = nil
                        }
                    }
                    if snap.frameHash != "no-ax" {
                        self.latestSnapshot = snap
                    }
                    self.sendJSON(payload)
                    completion?()
                }
            }
        }
    }

    /// Launch a task using canonical v2 `task.run` with `"lane": "cdp" | "auto" | "native" | "mcp"` and `orbit-<8-hex>`.
    /// `modeOverride` runs just this task in another mode (History uses it for dry-run replays) without changing the saved mode.
    public func runTask(_ text: String, lane: String? = nil, modeOverride: OxMode? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var runMode = modeOverride ?? mode
        if runMode == .drive && !OxPreferences.driveConsent { runMode = .background }
        let normalizedLane: String? = lane.map { raw in
            switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "cdp", "parallel_cdp", "browser": return "cdp"
            case "native", "desktop", "ax": return "native"
            case "mcp": return "mcp"
            default: return "auto"
            }
        }
        let selectedLane = normalizedLane ?? (parallelBrowserOrbit ? "cdp" : "auto")
        let orbitId = "orbit-" + OwnerProof.randomHex(bytes: 4)
        NativeExecutor.clearCancellation()
        cancellation.clearOrbit(orbitId)
        activeLocalOrbitId = orbitId
        localOrbitStartTime = ProcessInfo.processInfo.systemUptime
        lastSummary = ""
        lastAnswer = ""
        lastTaskOK = true
        companionState = .thinking
        chromeProfiles = AXInspector.discoverChromeProfiles()

        let orbit = OrbitSummary(
            id: orbitId,
            prompt: trimmed,
            lane: selectedLane,
            mode: runMode.rawValue,
            state: "thinking",
            statusText: "Planning…",
            elapsedMs: 0,
            steps: []
        )
        upsertOrbit(orbit)

        let msg: [String: Any] = [
            "type": "task.run",
            "task_id": orbitId,
            "orbit_id": orbitId,
            "text": trimmed,
            "mode": runMode.rawValue,
            "lane": selectedLane,
            "profiles": chromeProfiles.map { $0.toDictionary() },
        ]
        if connected {
            pushSnapshot(includeScreenshot: true) { [weak self] in
                self?.sendJSON(msg)
            }
        } else {
            pendingOutgoing.append(msg)
            statusText = "Queued until the OxEarth engine connects…"
        }
    }

    public func sendTask(_ text: String) {
        runTask(text, lane: nil)
    }

    /// Re-runs a past orbit's prompt in dry-run: the overlay previews every target and nothing is clicked or typed.
    public func replayOrbitInDryRun(_ orbit: OrbitSummary) {
        runTask(orbit.prompt, lane: orbit.lane, modeOverride: .dryRun)
    }

    /// Drive mode moves the real mouse and keyboard, so it needs the consent switch in Settings › Safety.
    public func setMode(_ newMode: OxMode) {
        if newMode == .drive && !OxPreferences.driveConsent {
            statusText = "Drive mode needs your OK first. Turn it on in Settings › Safety."
            return
        }
        mode = newMode
        sendJSON(["type": "mode.set", "mode": newMode.rawValue])
    }

    public func stopTask(orbitId: String? = nil, reason: String = "Stopped by user") {
        var payload: [String: Any] = ["type": "task.stop", "reason": reason]
        if let oid = orbitId {
            cancellation.cancelOrbit(oid)
            NativeExecutor.releaseAllHeld()
            if activeLocalOrbitId == oid {
                NativeExecutor.requestCancellation()
            }
            payload["orbit_id"] = oid
            clearGuideWaiting(orbitId: oid)
            approvedConfirmations.removeAll { $0.orbitId == oid }
            // Only this orbit's approval prompt goes away; other orbits keep theirs.
            removeConfirmations { $0.orbitId == oid }
            finalizeLocalOrbit(id: oid, ok: false, summary: reason, answer: nil, elapsedMs: 0)
            if activeOrbitCount == 0 && pendingConfirmQueue.isEmpty {
                companionState = .idle
                overlay.updateStatus(state: .idle, label: "")
            }
        } else {
            NativeExecutor.requestCancellation()
            cancellation.cancelAll(activeOrbitIds: orbits.filter(\.isActive).map(\.id))
            pendingConfirmQueue.removeAll()
            approvedConfirmations.removeAll()
            clearGuideWaiting()
            overlay.clearConfirm()
            for o in orbits where o.isActive {
                finalizeLocalOrbit(id: o.id, ok: false, summary: reason, answer: nil, elapsedMs: o.elapsedMs)
            }
            companionState = .paused
            overlay.updateStatus(state: .paused, label: "Stopped")
        }
        sendJSON(payload)
    }

    /// Removes matching approval requests; if the one on screen changed, swaps in the next queued request (or clears the pill).
    private func removeConfirmations(where shouldRemove: (PendingConfirmation) -> Bool) {
        let shownId = pendingConfirmQueue.first?.confirmId
        pendingConfirmQueue.removeAll(where: shouldRemove)
        let nextShown = pendingConfirmQueue.first
        guard nextShown?.confirmId != shownId else { return }
        overlay.clearConfirm()
        if let next = nextShown {
            companionState = .confirm
            overlay.showConfirm(next)
        } else if companionState == .confirm {
            companionState = activeOrbitCount > 0 ? .working : .idle
        }
    }

    public func stopActiveTask(reason: String) {
        stopTask(orbitId: nil, reason: reason)
    }

    public func startWatcher(name: String, condition: String, actionPrompt: String, target: String = "frame") {
        let cond = condition.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cond.isEmpty else { return }
        let wid = "watch-" + OwnerProof.randomHex(bytes: 4)
        let act = actionPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? String(cond.prefix(28))
            : name
        let canonicalSource = (target.lowercased() == "cdp") ? "cdp" : "frame"

        let localWatcher = WatcherSummary(
            id: wid,
            name: resolvedName,
            condition: cond,
            actionPrompt: act.isEmpty ? "Notify me" : act,
            state: "watching",
            active: true,
            checksCount: 0,
            triggersCount: 0,
            llmCalls: 0,
            lastChangeAt: nil,
            target: canonicalSource
        )
        watchers.insert(localWatcher, at: 0)
        sendJSON([
            "type": "watch.start",
            "watch_id": wid,
            "name": resolvedName,
            "condition": cond,
            "auto_action": localWatcher.actionPrompt,
            "source": canonicalSource,
        ])
    }

    public func stopWatcher(id: String) {
        watchers.removeAll { $0.id == id }
        sendJSON(["type": "watch.stop", "watch_id": id])
    }

    public func pinLastWorkflow(name: String? = nil) {
        sendJSON(["type": "workflow.pin", "name": name ?? ""])
    }

    public func replayWorkflow(_ filename: String) {
        sendJSON(["type": "workflow.replay", "filename": filename, "mode": mode.rawValue])
    }

    private func flushPendingOutgoing() {
        let queued = pendingOutgoing
        pendingOutgoing.removeAll()
        for msg in queued {
            sendRawJSON(msg)
        }
    }

    public func sendJSON(_ obj: [String: Any]) {
        guard connected else {
            pendingOutgoing.append(obj)
            return
        }
        sendRawJSON(obj)
    }

    private func sendRawJSON(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let text = String(data: data, encoding: .utf8) else { return }
        wsTask?.send(.string(text)) { _ in }
    }
}
