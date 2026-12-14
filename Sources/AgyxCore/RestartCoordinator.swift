import Foundation

/// A restart request a supervisor has taken on for one agy process.
public struct ClaimedRestart: Sendable, Equatable {
    /// When the supervisor stops agy.
    public enum Stop: Sendable, Equatable {
        /// Once agy has finished its current reply.
        case afterReply
        /// At this time (right away when it has passed).
        case at(Date)
    }

    /// The request's id; one made up for a request from an older agyx, which has none.
    public var id: String
    /// The record of the agy it was taken on for.
    public var info: RunInfo
    public var request: RestartRequest
    public var stop: Stop

    public var child: Int32 { info.child }
}

/// The agy a supervisor runs and the one restart it has taken on for it: a restart is
/// only ever acted on for the agy it was taken on for, and an agy has at most one.
/// Thread-safe: the SIGUSR1 handler, the task waiting to stop agy and the loop
/// waiting for agy to exit all use it.
public final class RestartCoordinator: @unchecked Sendable {
    public enum Offer: Sendable, Equatable {
        /// Taken on: stop agy as the claim says.
        case claimed(ClaimedRestart)
        /// The request already taken on, seen again (another SIGUSR1): nothing to do.
        case duplicate
        /// Not taken on: no agy runs, the request is for another agy, or one is taken
        /// on already. The request file goes, or is put back to `keep`, the request
        /// taken on.
        case rejected(keep: RestartRequest?)
    }

    /// What is left of an agy that exited.
    public struct Ending: Sendable, Equatable {
        /// The restart taken on for that agy, if any: the only one to carry out.
        public var claim: ClaimedRestart?
        /// The conversation agy was on as it was stopped for `claim`.
        public var conversation: String?
    }

    private let lock = NSLock()
    private var info: RunInfo?
    private var claim: ClaimedRestart?
    private var noted: String?

    public init() {}

    /// The running agy's record; nil between two agy processes.
    public var current: RunInfo? { lock.withLock { info } }

    /// A new agy runs: nothing is taken on for it yet.
    public func started(_ info: RunInfo) {
        lock.withLock {
            self.info = info
            claim = nil
            noted = nil
        }
    }

    /// Takes `request` on for the running agy, if it is for that agy and none is
    /// taken on for it yet. `now` is when a fixed delay starts.
    public func offer(_ request: RestartRequest, now: Date) -> Offer {
        lock.withLock {
            guard let info, !info.isRestarting else { return .rejected(keep: nil) }
            if let claim {
                return claim.request == request ? .duplicate : .rejected(keep: claim.request)
            }
            if let expected = request.expectedChild, expected != info.child { return .rejected(keep: nil) }
            let stop: ClaimedRestart.Stop = request.delay.map { .at(now.addingTimeInterval(max(0, $0))) } ?? .afterReply
            let c = ClaimedRestart(id: request.requestId ?? UUID().uuidString, info: info, request: request, stop: stop)
            claim = c
            return .claimed(c)
        }
    }

    /// Whether agy may be stopped for `c`: the agy it was taken on for still runs, and
    /// `c` is still the restart taken on for it.
    public func mayStop(_ c: ClaimedRestart) -> Bool {
        lock.withLock { claim?.id == c.id && info?.child == c.child }
    }

    /// Whether agy `child` still runs (it has not exited yet).
    public func isRunning(_ child: Int32) -> Bool {
        lock.withLock { child > 0 && info?.child == child }
    }

    /// Remembers the conversation agy was on as it is stopped for `c`.
    public func note(conversation: String?, for c: ClaimedRestart) {
        lock.withLock {
            if claim?.id == c.id, info?.child == c.child { noted = conversation }
        }
    }

    /// agy `child` exited: forgets it, and hands over the restart taken on for it, if
    /// any. Never a request taken on for another agy, nor one that was not taken on.
    public func ended(_ child: Int32) -> Ending {
        lock.withLock {
            defer {
                info = nil
                claim = nil
                noted = nil
            }
            guard let claim, claim.child == child, info?.child == child else { return Ending(claim: nil, conversation: nil) }
            return Ending(claim: claim, conversation: noted)
        }
    }
}
