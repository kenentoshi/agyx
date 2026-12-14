import Foundation

/// Keeps agy off a dangling unified-session marker for the menu bar app, apart from
/// its sign-in detection: the app asks it to check at launch, when "keep agy on the
/// chosen account" is turned on, and on every poll, whether or not the keychain
/// stamps changed. After a check that could not put the chosen account back it
/// waits 16 s, then 32 s, then 64 s between attempts, until one succeeds or the
/// marker is gone.
@MainActor
public final class DanglingMarkerRepairer {
    /// Waits after the 1st, 2nd and 3rd-or-later failed check in a row.
    public static let retryDelays: [TimeInterval] = [16, 32, 64]

    /// Failed checks in a row.
    public private(set) var failures = 0
    /// No check before this time.
    public private(set) var nextAttempt: Date?
    private var checking = false

    public init() {}

    /// Forgets earlier failures, so the next check runs right away.
    public func resetBackoff() {
        failures = 0
        nextAttempt = nil
    }

    /// Checks for a dangling marker and puts the chosen account back. Returns nil
    /// when it did not look: still backing off, a check already running, or the
    /// keychain stamps show no dangling marker (which costs no secret read).
    public func check(now: Date = Date()) async -> Store.AutoRepair? {
        guard !checking else { return nil }
        if let n = nextAttempt, now < n { return nil }
        checking = true
        defer { checking = false }
        guard await Task.detached(operation: { Store.slotStamps() }).value.suggestsDanglingMarker else {
            resetBackoff()
            return nil
        }
        let result = await Task.detached(operation: { await Store.autoRepairPinnedIfMissing() }).value
        record(result, at: now)
        return result
    }

    func record(_ result: Store.AutoRepair, at now: Date) {
        switch result {
        case .notNeeded, .attempted(.restored), .attempted(.superseded):
            resetBackoff()
        case .unreadable, .noPin, .attempted(.failed):
            failures += 1
            let delays = Self.retryDelays
            nextAttempt = now.addingTimeInterval(delays[min(failures, delays.count) - 1])
        }
    }
}
