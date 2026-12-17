import CoreGraphics
import Darwin
import Foundation
import os

/// Remembers which input OxEarth itself produced so its own synthetic clicks, scrolls and key presses
/// (including `Escape`) can never trip the kill switch or the mouse-takeover detector.
///
/// An event counts as ours when any of these is true:
/// 1. it carries `syntheticEventTag` in `eventSourceUserData`,
/// 2. its source process is this process,
/// 3. an injection is in progress, or one finished less than `cooldown` seconds ago
///    (covers events the OS re-posts or re-orders after our code returned).
public final class InjectedInputTracker: Sendable {
    public static let shared = InjectedInputTracker()

    /// Marker written to `eventSourceUserData` on every event OxEarth posts ("OXE1").
    public static let tag: Int64 = 0x4F58_4531
    /// How long after the last injection input is still treated as ours.
    public static let cooldown: TimeInterval = 0.30

    public let syntheticEventTag: Int64 = InjectedInputTracker.tag

    private struct State: Sendable {
        var depth = 0
        var lastFinished: TimeInterval = -.infinity
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    /// Monotonic clock used for every cooldown comparison.
    public static func uptime() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// Call right before posting synthetic input. Calls nest; every `markInjecting()` needs one `finishInjecting()`.
    public func markInjecting() {
        state.withLock { $0.depth += 1 }
    }

    /// Call after the last synthetic event of an action was posted. Starts the 0.30 s cooldown window.
    public func finishInjecting(now: TimeInterval = InjectedInputTracker.uptime()) {
        state.withLock {
            $0.depth = max(0, $0.depth - 1)
            $0.lastFinished = now
        }
    }

    /// Runs `body` between `markInjecting()` and `finishInjecting()`.
    public func withInjection<T>(_ body: () throws -> T) rethrows -> T {
        markInjecting()
        defer { finishInjecting() }
        return try body()
    }

    /// `true` while an injection is running or within the cooldown after it.
    public func isInjectingOrRecent(now: TimeInterval = InjectedInputTracker.uptime()) -> Bool {
        state.withLock { s in
            s.depth > 0 || (now - s.lastFinished) < Self.cooldown
        }
    }

    public var isInjecting: Bool {
        state.withLock { $0.depth > 0 }
    }

    /// `true` for events OxEarth posted itself or that arrive during/just after one of its injections.
    public func isSyntheticOrRecent(event: CGEvent, now: TimeInterval = InjectedInputTracker.uptime()) -> Bool {
        isSyntheticOrRecent(
            userData: event.getIntegerValueField(.eventSourceUserData),
            sourcePID: event.getIntegerValueField(.eventSourceUnixProcessID),
            now: now
        )
    }

    /// Pure core of `isSyntheticOrRecent(event:)` (unit-testable without a real `CGEvent`).
    public func isSyntheticOrRecent(
        userData: Int64,
        sourcePID: Int64 = 0,
        now: TimeInterval = InjectedInputTracker.uptime()
    ) -> Bool {
        if userData == syntheticEventTag { return true }
        if sourcePID != 0, sourcePID == Int64(getpid()) { return true }
        return isInjectingOrRecent(now: now)
    }

    /// Writes OxEarth's tag onto an outgoing event.
    public func tag(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
    }

    /// A private event source: synthetic events never merge with the real keyboard/mouse state, so a key the
    /// user is physically holding cannot leak modifiers into (or swallow) OxEarth's input.
    public func makeSource() -> CGEventSource? {
        CGEventSource(stateID: .privateState)
    }
}
