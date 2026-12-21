import CryptoKit
import Foundation

public enum OxMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case dryRun = "dry-run"
    case background = "background"
    case drive = "drive"
    case guide = "guide"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .dryRun: return "Preview"
        case .background: return "Background"
        case .drive: return "Drive"
        case .guide: return "Guide"
        }
    }

    public var subtitle: String {
        switch self {
        case .dryRun: return "Preview reticle · zero clicks"
        case .background: return "Runs quietly alongside your work"
        case .drive: return "Live pointer · move mouse to pause"
        case .guide: return "Ink arrows & highlights only"
        }
    }
}

public enum CompanionState: String, Codable, CaseIterable, Sendable {
    case idle, listening, thinking, working, confirm, paused, error, done
}

public struct RectBox: Codable, Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let w: Double
    public let h: Double

    public init(x: Double, y: Double, w: Double, h: Double) {
        self.x = x; self.y = y; self.w = w; self.h = h
    }

    public var centerX: Double { x + w / 2.0 }
    public var centerY: Double { y + h / 2.0 }

    public func toDictionary() -> [String: Any] {
        ["x": Int(x.rounded()), "y": Int(y.rounded()), "w": Int(w.rounded()), "h": Int(h.rounded())]
    }
}

public struct SixClocks: Codable, Equatable, Sendable {
    public let endpointMs: Int?
    public let feedbackMs: Int?
    public let pointerMs: Int?
    public let actionMs: Int?
    public let answerMs: Int?
    public let doneMs: Int?
    public let framesSent: Int?
    public let plannerCalls: Int?

    public enum CodingKeys: String, CodingKey {
        case endpointMs = "endpoint_ms"
        case feedbackMs = "feedback_ms"
        case pointerMs = "pointer_ms"
        case actionMs = "action_ms"
        case answerMs = "answer_ms"
        case doneMs = "done_ms"
        case framesSent = "frames_sent"
        case plannerCalls = "planner_calls"
    }

    public init(
        endpointMs: Int? = nil,
        feedbackMs: Int? = nil,
        pointerMs: Int? = nil,
        actionMs: Int? = nil,
        answerMs: Int? = nil,
        doneMs: Int? = nil,
        framesSent: Int? = nil,
        plannerCalls: Int? = nil
    ) {
        self.endpointMs = endpointMs
        self.feedbackMs = feedbackMs
        self.pointerMs = pointerMs
        self.actionMs = actionMs
        self.answerMs = answerMs
        self.doneMs = doneMs
        self.framesSent = framesSent
        self.plannerCalls = plannerCalls
    }
}

public struct OrbitStepSummary: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let command: String
    public let status: String
    public let elapsedMs: Int
    public let verified: Bool
    public let verifiedValue: String?

    public enum CodingKeys: String, CodingKey {
        case id, index, label, intent, command, status, ok, verified
        case elapsedMs = "elapsed_ms"
        case verifiedValue = "verified_value"
    }

    public init(
        id: String,
        label: String,
        command: String,
        status: String,
        elapsedMs: Int,
        verified: Bool = false,
        verifiedValue: String? = nil
    ) {
        self.id = id
        self.label = label
        self.command = command
        self.status = status
        self.elapsedMs = elapsedMs
        self.verified = verified
        self.verifiedValue = verifiedValue
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let idx = try? c.decodeIfPresent(Int.self, forKey: .index)
        if let decodedId = try? c.decodeIfPresent(String.self, forKey: .id), !decodedId.isEmpty {
            self.id = decodedId
        } else if let idx {
            self.id = "step-\(idx)"
        } else {
            self.id = String(UUID().uuidString.prefix(8)).lowercased()
        }
        let cmd = (try? c.decodeIfPresent(String.self, forKey: .command)) ?? ""
        self.command = cmd
        let decodedLabel = (try? c.decodeIfPresent(String.self, forKey: .label))
            ?? (try? c.decodeIfPresent(String.self, forKey: .intent))
            ?? cmd
        self.label = decodedLabel
        let isVerified = (try? c.decodeIfPresent(Bool.self, forKey: .verified)) ?? false
        self.verified = isVerified
        if let decodedStatus = try? c.decodeIfPresent(String.self, forKey: .status), !decodedStatus.isEmpty {
            self.status = decodedStatus
        } else if let ok = try? c.decodeIfPresent(Bool.self, forKey: .ok) {
            if !ok {
                self.status = "failed"
            } else {
                self.status = isVerified ? "verified" : "done"
            }
        } else {
            self.status = "running"
        }
        self.elapsedMs = (try? c.decodeIfPresent(Int.self, forKey: .elapsedMs)) ?? 0
        self.verifiedValue = try? c.decodeIfPresent(String.self, forKey: .verifiedValue)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(label, forKey: .label)
        try c.encode(command, forKey: .command)
        try c.encode(status, forKey: .status)
        try c.encode(elapsedMs, forKey: .elapsedMs)
        try c.encode(verified, forKey: .verified)
        try c.encodeIfPresent(verifiedValue, forKey: .verifiedValue)
    }

    public var formattedClock: String {
        if elapsedMs < 100 {
            return String(format: "%.2f s", Double(max(10, elapsedMs)) / 1000.0)
        }
        return String(format: "%.1f s", Double(elapsedMs) / 1000.0)
    }
}

public struct OrbitSummary: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let prompt: String
    public let lane: String
    public let mode: String
    public let state: String
    public let statusText: String
    public let elapsedMs: Int
    public let steps: [OrbitStepSummary]
    public let answer: String?
    public let clocks: SixClocks?

    public enum CodingKeys: String, CodingKey {
        case id
        case orbitId = "orbit_id"
        case prompt, text, lane, mode, status, state, summary, steps, answer, clocks
        case statusText = "status_text"
        case elapsedMs = "elapsed_ms"
    }

    public init(
        id: String,
        prompt: String,
        lane: String = "auto",
        mode: String = "background",
        state: String = "working",
        statusText: String = "",
        elapsedMs: Int = 0,
        steps: [OrbitStepSummary] = [],
        answer: String? = nil,
        clocks: SixClocks? = nil
    ) {
        self.id = id
        self.prompt = prompt
        self.lane = lane
        self.mode = mode
        self.state = state
        self.statusText = statusText
        self.elapsedMs = elapsedMs
        self.steps = steps
        self.answer = answer
        self.clocks = clocks
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedId = (try? c.decodeIfPresent(String.self, forKey: .orbitId))
            ?? (try? c.decodeIfPresent(String.self, forKey: .id))
            ?? String(UUID().uuidString.prefix(8)).lowercased()
        self.id = decodedId
        self.prompt = (try? c.decodeIfPresent(String.self, forKey: .prompt))
            ?? (try? c.decodeIfPresent(String.self, forKey: .text))
            ?? ""
        self.lane = (try? c.decodeIfPresent(String.self, forKey: .lane)) ?? "auto"
        self.mode = (try? c.decodeIfPresent(String.self, forKey: .mode)) ?? "background"
        let decodedStatus = (try? c.decodeIfPresent(String.self, forKey: .status))
            ?? (try? c.decodeIfPresent(String.self, forKey: .state))
            ?? "working"
        self.state = decodedStatus
        let decodedSummary = (try? c.decodeIfPresent(String.self, forKey: .summary))
            ?? (try? c.decodeIfPresent(String.self, forKey: .statusText))
            ?? ""
        self.statusText = decodedSummary
        let decodedClocks = try? c.decodeIfPresent(SixClocks.self, forKey: .clocks)
        self.clocks = decodedClocks
        self.elapsedMs = (try? c.decodeIfPresent(Int.self, forKey: .elapsedMs))
            ?? decodedClocks?.doneMs
            ?? decodedClocks?.actionMs
            ?? 0
        self.steps = (try? c.decodeIfPresent([OrbitStepSummary].self, forKey: .steps)) ?? []
        let decodedAnswer = try? c.decodeIfPresent(String.self, forKey: .answer)
        if let ans = decodedAnswer, !ans.isEmpty {
            self.answer = ans
        } else if decodedStatus.lowercased() == "done" && !decodedSummary.isEmpty {
            self.answer = decodedSummary
        } else {
            self.answer = nil
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .orbitId)
        try c.encode(prompt, forKey: .prompt)
        try c.encode(lane, forKey: .lane)
        try c.encode(mode, forKey: .mode)
        try c.encode(state, forKey: .status)
        try c.encode(statusText, forKey: .summary)
        try c.encode(elapsedMs, forKey: .elapsedMs)
        try c.encode(steps, forKey: .steps)
        try c.encodeIfPresent(answer, forKey: .answer)
        try c.encodeIfPresent(clocks, forKey: .clocks)
    }

    public var isActive: Bool {
        let s = state.lowercased()
        return s == "queued" || s == "thinking" || s == "working" || s == "confirm" || s == "paused" || s == "running" || s == "listening"
    }

    public var laneBadge: String {
        switch lane.lowercased() {
        case "parallel_cdp", "cdp", "browser": return "Browser"
        case "native", "desktop", "ax": return "Desktop"
        case "mcp": return "Connected tool"
        default: return "Mac + Web"
        }
    }
}

public struct WatcherSummary: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let condition: String
    public let actionPrompt: String
    public let active: Bool
    public let state: String
    public let checksCount: Int
    public let triggersCount: Int
    public let llmCalls: Int
    public let lastChangeAt: String?
    public let target: String

    public enum CodingKeys: String, CodingKey {
        case id
        case watchId = "watch_id"
        case watcherId = "watcher_id"
        case name, condition, active, state, source, target, checks, triggers
        case autoAction = "auto_action"
        case actionPrompt = "action_prompt"
        case checksCount = "checks_count"
        case triggersCount = "triggers_count"
        case llmCalls = "llm_calls"
        case lastChange = "last_change"
        case lastChangeAt = "last_change_at"
    }

    public init(
        id: String,
        name: String,
        condition: String,
        actionPrompt: String,
        state: String = "watching",
        active: Bool? = nil,
        checksCount: Int = 0,
        triggersCount: Int = 0,
        llmCalls: Int = 0,
        lastChangeAt: String? = nil,
        target: String = "frame"
    ) {
        self.id = id
        self.name = name
        self.condition = condition
        self.actionPrompt = actionPrompt
        self.state = state
        let low = state.lowercased()
        self.active = active ?? (low == "watching" || low == "triggered" || low == "active")
        self.checksCount = checksCount
        self.triggersCount = triggersCount
        self.llmCalls = llmCalls
        self.lastChangeAt = lastChangeAt
        self.target = target
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decodeIfPresent(String.self, forKey: .watchId))
            ?? (try? c.decodeIfPresent(String.self, forKey: .watcherId))
            ?? (try? c.decodeIfPresent(String.self, forKey: .id))
            ?? String(UUID().uuidString.prefix(8)).lowercased()
        self.name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? "Screen Watcher"
        self.condition = (try? c.decodeIfPresent(String.self, forKey: .condition)) ?? ""
        self.actionPrompt = (try? c.decodeIfPresent(String.self, forKey: .autoAction))
            ?? (try? c.decodeIfPresent(String.self, forKey: .actionPrompt))
            ?? ""
        let decodedChecks = (try? c.decodeIfPresent(Int.self, forKey: .checks))
            ?? (try? c.decodeIfPresent(Int.self, forKey: .checksCount))
            ?? 0
        let decodedTriggers = (try? c.decodeIfPresent(Int.self, forKey: .triggers))
            ?? (try? c.decodeIfPresent(Int.self, forKey: .triggersCount))
            ?? 0
        self.checksCount = decodedChecks
        self.triggersCount = decodedTriggers
        self.llmCalls = (try? c.decodeIfPresent(Int.self, forKey: .llmCalls)) ?? 0
        self.lastChangeAt = (try? c.decodeIfPresent(String.self, forKey: .lastChange))
            ?? (try? c.decodeIfPresent(String.self, forKey: .lastChangeAt))
        self.target = (try? c.decodeIfPresent(String.self, forKey: .source))
            ?? (try? c.decodeIfPresent(String.self, forKey: .target))
            ?? "frame"

        let decodedState = try? c.decodeIfPresent(String.self, forKey: .state)
        let decodedActive = try? c.decodeIfPresent(Bool.self, forKey: .active)
        if let act = decodedActive {
            self.active = act
            if let st = decodedState, !st.isEmpty {
                self.state = st
            } else {
                self.state = !act ? "stopped" : (decodedTriggers > 0 ? "triggered" : "watching")
            }
        } else if let st = decodedState, !st.isEmpty {
            self.state = st
            let low = st.lowercased()
            self.active = (low == "watching" || low == "triggered" || low == "active")
        } else {
            self.active = true
            self.state = decodedTriggers > 0 ? "triggered" : "watching"
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .watchId)
        try c.encode(name, forKey: .name)
        try c.encode(condition, forKey: .condition)
        try c.encode(actionPrompt, forKey: .autoAction)
        try c.encode(active, forKey: .active)
        try c.encode(state, forKey: .state)
        try c.encode(checksCount, forKey: .checks)
        try c.encode(triggersCount, forKey: .triggers)
        try c.encode(llmCalls, forKey: .llmCalls)
        try c.encodeIfPresent(lastChangeAt, forKey: .lastChange)
        try c.encode(target, forKey: .source)
    }

    public var isActive: Bool {
        guard active else { return false }
        let s = state.lowercased()
        return s == "watching" || s == "triggered" || s == "active"
    }
}

public struct ChromeProfileInfo: Codable, Identifiable, Equatable, Sendable {
    public var id: String { directory }
    public let directory: String
    public let name: String
    public let email: String
    public let gaiaName: String

    public enum CodingKeys: String, CodingKey {
        case directory = "dir"
        case name, email
        case gaiaName = "gaia_name"
    }

    public init(directory: String, name: String, email: String, gaiaName: String) {
        self.directory = directory
        self.name = name
        self.email = email
        self.gaiaName = gaiaName
    }

    public var displayLabel: String {
        if !email.isEmpty && !name.isEmpty { return "\(name) (\(email))" }
        if !email.isEmpty { return email }
        return name.isEmpty ? directory : name
    }

    public func toDictionary() -> [String: Any] {
        [
            "dir": directory,
            "name": name,
            "email": email,
            "gaia_name": gaiaName,
        ]
    }
}

public struct AXElementSnapshot: Codable, Equatable, Sendable {
    public let id: String
    public let role: String
    public let name: String
    public let title: String
    public let frame: RectBox?
    public let value: String?

    public init(id: String, role: String, name: String, title: String, frame: RectBox?, value: String? = nil) {
        self.id = id; self.role = role; self.name = name; self.title = title; self.frame = frame; self.value = value
    }
}

public struct WorkflowSummary: Codable, Identifiable, Equatable, Sendable {
    public var id: String { filename }
    public let filename: String
    public let name: String
    public let steps: Int
    public let prompt: String
    public let heals: Int
    public let ai_ms: Int?
    public let replay_ms: Int?
}

public struct PendingConfirmation: Identifiable, Equatable, Sendable {
    public var id: String { confirmId }
    public let confirmId: String
    public let ticketNonce: String
    public let command: String
    public let actionSummary: String
    public let intent: String
    public let reason: String
    public let targetFrame: RectBox?
    public let ttlSeconds: Int
    public let orbitId: String?

    public init(
        confirmId: String,
        ticketNonce: String,
        command: String,
        actionSummary: String,
        intent: String,
        reason: String,
        targetFrame: RectBox?,
        ttlSeconds: Int,
        orbitId: String? = nil
    ) {
        self.confirmId = confirmId
        self.ticketNonce = ticketNonce
        self.command = command
        self.actionSummary = actionSummary
        self.intent = intent
        self.reason = reason
        self.targetFrame = targetFrame
        self.ttlSeconds = ttlSeconds
        self.orbitId = orbitId
    }
}

public enum OwnerProof {
    public static func randomHex(bytes count: Int = 32) -> String {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        precondition(status == errSecSuccess, "CSPRNG SecRandomCopyBytes failed (status=\(status))")
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    public static func compute(token: String, role: String, nonce: String) -> String {
        let key = SymmetricKey(data: Data(token.utf8))
        let msg = Data("oxearth-v1:\(role):\(nonce)".utf8)
        let mac = HMAC<SHA256>.authenticationCode(for: msg, using: key)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    public static func verify(token: String, role: String, nonce: String, proof: String) -> Bool {
        guard token.count >= 32, nonce.count >= 16, proof.count == 64 else { return false }
        let expected = compute(token: token, role: role, nonce: nonce)
        guard expected.count == proof.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(expected.utf8, proof.utf8) {
            diff |= (a ^ b)
        }
        return diff == 0
    }
}
