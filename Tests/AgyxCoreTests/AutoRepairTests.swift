import Foundation
import Testing
@testable import AgyxCore

/// Test accounts.
enum Acct {
    static func mail(_ user: String) -> String { user + "@" + "agyx.test" }
    /// In agy's standard slot.
    static let std = mail("std")
    /// Saved and chosen in agyx.
    static let pin = mail("pin")
    /// agy's unified-session sign-in.
    static let uni = mail("uni")
    /// Signs in through agy while agyx is refreshing a token.
    static let racer = mail("racer")
    /// Chosen but never saved.
    static let ghost = mail("ghost")
}

/// Review r1 fixes: automatic repairs only act on a confirmed-missing slot, give way
/// to sign-ins and switches that complete during a token refresh, the menu bar keeps
/// retrying a dangling marker, and a switch that took effect keeps the pin in step
/// even when cleanup fails. Part of the serialized `UnifiedSlotTests` suite.
extension UnifiedSlotTests {
    // MARK: 7. slotState probe

    /// How a slot can be unreadable.
    enum Unreadable: String, CaseIterable, Sendable {
        case readFails, noEmail, badFormat

        /// Leaves the unified session in place but unreadable.
        func apply(to sb: Sandbox) throws {
            switch self {
            case .readFails:
                sb.keychain.inject(.get, service: Store.agyService, account: Store.agyUnifiedAccount)
            case .noEmail:
                let slot = AgySlot(token: Sandbox.token("u"), authMethod: "consumer", idTokenEmail: nil,
                                   writerID: "w-uni", unified: true)
                try sb.keychain.set(service: Store.agyService, account: Store.agyUnifiedAccount,
                                    value: String(decoding: try JSONEncoder().encode(slot), as: UTF8.self))
            case .badFormat:
                try sb.keychain.set(service: Store.agyService, account: Store.agyUnifiedAccount, value: "not json")
            }
        }
    }

    enum StateKind: Equatable {
        case signedIn(String, unified: Bool)
        case missing(unified: Bool)
        case unreadable(unified: Bool)

        init(_ s: Store.SlotState) {
            switch s {
            case .signedIn(let e, let u): self = .signedIn(e, unified: u)
            case .missing(let u): self = .missing(unified: u)
            case .unreadable(_, let u): self = .unreadable(unified: u)
            }
        }
    }

    @Test func slotStateTellsMissingFromUnreadable() async throws {
        let cases: [(String, (Sandbox) throws -> Void, StateKind)] = [
            ("nothing", { _ in }, .missing(unified: false)),
            ("standard", { try $0.putStandard(Acct.std) }, .signedIn(Acct.std, unified: false)),
            ("standard read fails", {
                try $0.putStandard(Acct.std)
                $0.keychain.inject(.get, service: Store.agyService, account: Store.agyAccount)
            }, .unreadable(unified: false)),
            ("standard bad format", {
                try $0.keychain.set(service: Store.agyService, account: Store.agyAccount, value: "{")
            }, .unreadable(unified: false)),
            ("dangling marker", { try $0.putStandard(Acct.std); try $0.touch(Store.agyUnifiedFlagURL) },
             .missing(unified: true)),
            ("unified", { try $0.putUnifiedSession(Acct.uni) }, .signedIn(Acct.uni, unified: true)),
        ] + Unreadable.allCases.map { u in
            ("unified \(u)", { try $0.putUnifiedSession(Acct.uni); try u.apply(to: $0) }, .unreadable(unified: true))
        }
        for (name, setup, expected) in cases {
            try await Sandbox.run { sb in
                try setup(sb)
                let state = Store.slotState()
                #expect(StateKind(state) == expected, "\(name): \(state)")
                #expect(Store.slotEmail() == state.email, "\(name)")
            }
        }
    }

    @Test(arguments: Unreadable.allCases, [false, true])
    func launchLeavesUnreadableUnifiedSlotAlone(_ kind: Unreadable, withPin: Bool) async throws {
        try await Sandbox.run { sb in
            try sb.putStandard(Acct.std)
            try sb.putUnifiedSession(Acct.uni)
            try kind.apply(to: sb)
            if withPin {
                try sb.saveAccount(Acct.pin)
                try Store.setPinned(Acct.pin)
            }
            let refreshes = CallCounter()
            Store.freshTokenOverride = { _ in refreshes.hit(); return Sandbox.token("b") }
            let before = sb.snapshot()
            let attempts = sb.keychain.attempts

            let r = try await Store.ensureSlotReadyForLaunch()
            guard case .leftUnreadable = r else {
                Issue.record("expected .leftUnreadable, got \(r)")
                return
            }
            let auto = await Store.autoRepairPinnedIfMissing()
            guard case .unreadable = auto else {
                Issue.record("expected .unreadable, got \(auto)")
                return
            }
            #expect(sb.keychain.attempts == attempts, "no keychain write or delete")
            #expect(sb.snapshot() == before, "marker, unified item, mirrors and pin all kept")
            #expect(refreshes.count == 0)
        }
    }

    @Test(arguments: Unreadable.allCases, [false, true]) @MainActor
    func menuBarLeavesUnreadableUnifiedSlotAlone(_ kind: Unreadable, withPin: Bool) async throws {
        try await Sandbox.run { sb in
            try sb.putStandard(Acct.std)
            try sb.putUnifiedSession(Acct.uni)
            try kind.apply(to: sb)
            // A failing keychain also hides the item's stamps, so the repairer probes.
            sb.keychain.inject(.stamps, service: Store.agyService, account: Store.agyUnifiedAccount)
            if withPin {
                try sb.saveAccount(Acct.pin)
                try Store.setPinned(Acct.pin)
            }
            let before = sb.snapshot()
            let attempts = sb.keychain.attempts

            let repairer = DanglingMarkerRepairer()
            let r = await repairer.check()
            guard case .unreadable = r else {
                Issue.record("expected .unreadable, got \(String(describing: r))")
                return
            }
            #expect(sb.keychain.attempts == attempts)
            #expect(sb.snapshot() == before)
            #expect(repairer.failures == 1, "keeps checking later")
        }
    }

    @Test func launchLeavesUnreadableStandardSlotAlone() async throws {
        try await Sandbox.run { sb in
            try sb.putStandard(Acct.std)
            sb.keychain.inject(.get, service: Store.agyService, account: Store.agyAccount)
            try sb.saveAccount(Acct.pin)
            try Store.setPinned(Acct.pin)
            let before = sb.snapshot()
            let attempts = sb.keychain.attempts
            let r = try await Store.ensureSlotReadyForLaunch()
            guard case .leftUnreadable = r else {
                Issue.record("expected .leftUnreadable, got \(r)")
                return
            }
            #expect(sb.keychain.attempts == attempts)
            #expect(sb.snapshot() == before)
        }
    }

    // MARK: 8. sign-ins during a token refresh win

    enum Refresh: String, CaseIterable, Sendable { case succeeds, fails }

    /// A token refresh during which agy completes a unified sign-in as `email`.
    static func refreshRacingSignIn(_ sb: Sandbox, as email: String, then refresh: Refresh,
                                    counter: CallCounter) -> @Sendable (String) async throws -> OAuthToken {
        { pin in
            counter.hit()
            try sb.putUnifiedSession(email)
            switch refresh {
            case .succeeds: return Sandbox.token("fresh-\(pin)")
            case .fails: throw AgyxError.failed("offline")
            }
        }
    }

    /// The state agy left after signing in as `email`, untouched by agyx.
    static func expectSignInKept(_ sb: Sandbox, email: String, standard: String?, pin: String?,
                                 since attempts: [String]) throws {
        #expect(Store.slotEmail() == email)
        #expect(sb.exists(Store.agyUnifiedFlagURL))
        #expect(sb.exists(Store.agyUnifiedFileURL))
        #expect(sb.exists(Store.agyLegacyFileURL))
        let raw = try #require(sb.keychain.raw(service: Store.agyService, account: Store.agyUnifiedAccount))
        #expect(try Store.decodeSlot(raw, account: Store.agyUnifiedAccount).idTokenEmail == email)
        #expect((try? Store.readStandardSlot())?.idTokenEmail == standard)
        #expect(Store.pinned() == pin)
        // Only agy's own write of the unified item happened.
        #expect(Array(sb.keychain.attempts.dropFirst(attempts.count)) == ["set \(Store.agyService)/\(Store.agyUnifiedAccount)"])
    }

    @Test(arguments: Refresh.allCases)
    func launchGivesWayToSignInDuringRefresh(_ refresh: Refresh) async throws {
        try await Sandbox.run { sb in
            try sb.putStandard(Acct.std)
            try sb.touch(Store.agyUnifiedFlagURL)
            try sb.saveAccount(Acct.pin)
            try Store.setPinned(Acct.pin)
            let counter = CallCounter()
            Store.freshTokenOverride = Self.refreshRacingSignIn(sb, as: Acct.racer, then: refresh, counter: counter)
            let attempts = sb.keychain.attempts

            #expect(try await Store.ensureSlotReadyForLaunch() == .superseded)
            #expect(counter.count == 1)
            try Self.expectSignInKept(sb, email: Acct.racer, standard: Acct.std, pin: Acct.pin, since: attempts)
        }
    }

    @Test(arguments: Refresh.allCases)
    func menuBarGivesWayToSignInDuringRefresh(_ refresh: Refresh) async throws {
        try await Sandbox.run { sb in
            try sb.putStandard(Acct.std)
            try sb.touch(Store.agyUnifiedFlagURL)
            try sb.saveAccount(Acct.pin)
            try Store.setPinned(Acct.pin)
            let counter = CallCounter()
            Store.freshTokenOverride = Self.refreshRacingSignIn(sb, as: Acct.racer, then: refresh, counter: counter)
            let attempts = sb.keychain.attempts

            #expect(await Store.autoRepairPinnedIfMissing() == .attempted(.superseded))
            #expect(counter.count == 1)
            try Self.expectSignInKept(sb, email: Acct.racer, standard: Acct.std, pin: Acct.pin, since: attempts)
        }
    }

    /// The menu bar's "a running session refreshed another account" restore.
    @Test(arguments: Refresh.allCases)
    func driftRestoreGivesWayToSignInDuringRefresh(_ refresh: Refresh) async throws {
        try await Sandbox.run { sb in
            try sb.putStandard(Acct.std)
            try sb.saveAccount(Acct.std)
            try sb.saveAccount(Acct.pin)
            try Store.setPinned(Acct.pin)
            let created = try #require(Store.slotStamps().standard?.created)
            let observed = Store.slotState()
            #expect(observed == .signedIn(email: Acct.std, unified: false))
            let counter = CallCounter()
            Store.freshTokenOverride = Self.refreshRacingSignIn(sb, as: Acct.racer, then: refresh, counter: counter)
            let attempts = sb.keychain.attempts

            #expect(await Store.restorePinnedIfUnchanged(Acct.pin, observed: observed, observedCreated: created,
                                                         pinWas: Acct.pin) == .superseded)
            try Self.expectSignInKept(sb, email: Acct.racer, standard: Acct.std, pin: Acct.pin, since: attempts)
        }
    }

    @Test(arguments: Refresh.allCases)
    func repairGivesWayToSwitchDuringRefresh(_ refresh: Refresh) async throws {
        try await Sandbox.run { sb in
            try sb.putStandard(Acct.std)
            try sb.touch(Store.agyUnifiedFlagURL)
            try sb.saveAccount(Acct.pin)
            try Store.setPinned(Acct.pin)
            // Another agyx (CLI, menu) chooses another account meanwhile.
            Store.freshTokenOverride = { _ in
                try Store.setPinned(Acct.uni)
                if refresh == .fails { throw AgyxError.failed("offline") }
                return Sandbox.token("b")
            }
            let attempts = sb.keychain.attempts

            #expect(try await Store.ensureSlotReadyForLaunch() == .superseded)
            #expect(Store.pinned() == Acct.uni)
            #expect(sb.exists(Store.agyUnifiedFlagURL))
            #expect(try Store.readStandardSlot().idTokenEmail == Acct.std)
            #expect(sb.keychain.attempts == attempts)
        }
    }

    @Test func restoreWithoutInterferenceStillRestores() async throws {
        try await Sandbox.run { sb in
            try sb.putStandard(Acct.std)
            try sb.touch(Store.agyUnifiedFlagURL)
            try sb.saveAccount(Acct.pin)
            try Store.setPinned(Acct.pin)
            #expect(await Store.autoRepairPinnedIfMissing() == .attempted(.restored(Store.SwitchOutcome(email: Acct.pin))))
            #expect(!sb.exists(Store.agyUnifiedFlagURL))
            #expect(Store.slotEmail() == Acct.pin)
            #expect(Store.pinned() == Acct.pin)
        }
    }

    @Test func autoRepairOnlyActsOnDanglingMarker() async throws {
        try await Sandbox.run { sb in
            try sb.saveAccount(Acct.pin)
            try Store.setPinned(Acct.pin)
            let attempts = sb.keychain.attempts
            // Plainly signed out (no marker): the menu bar leaves it to agy.
            #expect(await Store.autoRepairPinnedIfMissing() == .notNeeded)
            try sb.putStandard(Acct.std)
            #expect(await Store.autoRepairPinnedIfMissing() == .notNeeded)
            #expect(sb.keychain.attempts.count == attempts.count + 1)  // putStandard only
        }
    }

    @Test func autoRepairWithoutSavedPinDoesNothing() async throws {
        try await Sandbox.run { sb in
            try sb.touch(Store.agyUnifiedFlagURL)
            try Store.setPinned(Acct.ghost)
            #expect(await Store.autoRepairPinnedIfMissing() == .noPin)
            #expect(sb.exists(Store.agyUnifiedFlagURL))
            #expect(sb.keychain.attempts.isEmpty)
        }
    }

    // MARK: 9. menu bar: launch check, retries, re-enabling

    @Test @MainActor func repairerFixesMarkerDanglingAtLaunch() async throws {
        try await Sandbox.run { sb in
            try sb.putStandard(Acct.std)
            try sb.touch(Store.agyUnifiedFlagURL)
            try sb.saveAccount(Acct.pin)
            try Store.setPinned(Acct.pin)
            // The app's launch baseline, taken before the check: no change to wait for.
            #expect(Store.slotStamps().suggestsDanglingMarker)

            let repairer = DanglingMarkerRepairer()
            #expect(await repairer.check() == .attempted(.restored(Store.SwitchOutcome(email: Acct.pin))))
            #expect(!sb.exists(Store.agyUnifiedFlagURL))
            #expect(Store.slotEmail() == Acct.pin)
            #expect(repairer.failures == 0)
            #expect(repairer.nextAttempt == nil)
            // Fixed: later checks find nothing to do.
            #expect(await repairer.check() == nil)
        }
    }

    enum ValidSession: String, CaseIterable, Sendable { case standard, unified }

    @Test(arguments: ValidSession.allCases) @MainActor
    func repairerLeavesValidSessionAloneAtLaunch(_ session: ValidSession) async throws {
        try await Sandbox.run { sb in
            switch session {
            case .standard: try sb.putStandard(Acct.std)
            case .unified: try sb.putUnifiedSession(Acct.uni)
            }
            try sb.saveAccount(Acct.pin)
            try Store.setPinned(Acct.pin)
            let baseline = Store.slotStamps()
            let before = sb.snapshot()
            let attempts = sb.keychain.attempts
            let refreshes = CallCounter()
            Store.freshTokenOverride = { _ in refreshes.hit(); return Sandbox.token("x") }

            let repairer = DanglingMarkerRepairer()
            #expect(await repairer.check() == nil)
            #expect(refreshes.count == 0)
            #expect(sb.keychain.attempts == attempts)
            #expect(sb.snapshot() == before)
            // Nothing a later poll would mistake for a new sign-in.
            #expect(Store.slotStamps() == baseline)
            #expect(!Store.slotStamps().isNewSignIn(since: baseline))
        }
    }

    /// Network that can be switched on and off during a test.
    final class Network: @unchecked Sendable {
        private let lock = NSLock()
        private var _up = false
        var up: Bool {
            get { lock.withLock { _up } }
            set { lock.withLock { _up = newValue } }
        }
    }

    @Test @MainActor func repairerRetriesWithBackoffUntilItSucceeds() async throws {
        try await Sandbox.run { sb in
            try sb.putStandard(Acct.std)
            try sb.touch(Store.agyUnifiedFlagURL)
            try sb.saveAccount(Acct.pin)
            try Store.setPinned(Acct.pin)
            let net = Network()
            let refreshes = CallCounter()
            Store.freshTokenOverride = { pin in
                refreshes.hit()
                guard net.up else { throw AgyxError.failed("offline") }
                return Sandbox.token("fresh-\(pin)")
            }
            let repairer = DanglingMarkerRepairer()
            let t0 = Date(timeIntervalSinceReferenceDate: 1_000_000)

            // Offline at launch: fails, keeps the marker, backs off 16 s.
            #expect(await repairer.check(now: t0) == .attempted(.failed("offline")))
            #expect(repairer.failures == 1)
            #expect(repairer.nextAttempt == t0.addingTimeInterval(16))
            #expect(sb.exists(Store.agyUnifiedFlagURL))
            // An unchanged keychain does not stop retries; back-off only spaces them.
            #expect(await repairer.check(now: t0.addingTimeInterval(15)) == nil)
            #expect(refreshes.count == 1)

            var t = t0.addingTimeInterval(16)
            for (n, wait) in [(2, 32.0), (3, 64.0), (4, 64.0)] {
                #expect(await repairer.check(now: t) == .attempted(.failed("offline")))
                #expect(repairer.failures == n)
                #expect(repairer.nextAttempt == t.addingTimeInterval(wait))
                #expect(await repairer.check(now: t.addingTimeInterval(wait - 1)) == nil)
                t = t.addingTimeInterval(wait)
            }
            #expect(refreshes.count == 4)

            // Back online: the next due check restores the chosen account.
            net.up = true
            #expect(await repairer.check(now: t) == .attempted(.restored(Store.SwitchOutcome(email: Acct.pin))))
            #expect(repairer.failures == 0)
            #expect(repairer.nextAttempt == nil)
            #expect(!sb.exists(Store.agyUnifiedFlagURL))
            #expect(Store.slotEmail() == Acct.pin)
        }
    }

    @Test @MainActor func reenablingKeepPinnedChecksRightAway() async throws {
        try await Sandbox.run { sb in
            try sb.touch(Store.agyUnifiedFlagURL)
            try sb.saveAccount(Acct.pin)
            try Store.setPinned(Acct.pin)
            let net = Network()
            Store.freshTokenOverride = { pin in
                guard net.up else { throw AgyxError.failed("offline") }
                return Sandbox.token("fresh-\(pin)")
            }
            let repairer = DanglingMarkerRepairer()
            let t0 = Date(timeIntervalSinceReferenceDate: 2_000_000)
            #expect(await repairer.check(now: t0) == .attempted(.failed("offline")))
            #expect(await repairer.check(now: t0.addingTimeInterval(1)) == nil)

            // What togglePinned does when turned on.
            net.up = true
            repairer.resetBackoff()
            #expect(await repairer.check(now: t0.addingTimeInterval(1)) == .attempted(.restored(Store.SwitchOutcome(email: Acct.pin))))
            #expect(Store.slotEmail() == Acct.pin)
        }
    }

    @Test @MainActor func repairerForgetsBackoffOnceMarkerIsGone() async throws {
        try await Sandbox.run { sb in
            try sb.touch(Store.agyUnifiedFlagURL)
            let repairer = DanglingMarkerRepairer()
            let t0 = Date(timeIntervalSinceReferenceDate: 3_000_000)
            #expect(await repairer.check(now: t0) == .noPin)
            #expect(repairer.failures == 1)
            try FileManager.default.removeItem(at: Store.agyUnifiedFlagURL)
            #expect(await repairer.check(now: t0.addingTimeInterval(16)) == nil)
            #expect(repairer.failures == 0)
            #expect(repairer.nextAttempt == nil)
        }
    }

    @Test @MainActor func repairerBackoffTable() {
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        let cases: [(Store.AutoRepair, Bool)] = [
            (.notNeeded, false),
            (.attempted(.restored(Store.SwitchOutcome(email: Acct.pin))), false),
            (.attempted(.restored(Store.SwitchOutcome(email: Acct.pin, leftovers: ["x"]))), false),
            (.attempted(.superseded), false),
            (.attempted(.failed("offline")), true),
            (.unreadable("keychain"), true),
            (.noPin, true),
        ]
        for (result, backsOff) in cases {
            let r = DanglingMarkerRepairer()
            r.record(.attempted(.failed("earlier")), at: t0)
            r.record(result, at: t0)
            #expect(r.failures == (backsOff ? 2 : 0), "\(result)")
            #expect(r.nextAttempt == (backsOff ? t0.addingTimeInterval(32) : nil), "\(result)")
        }
    }

    // MARK: 10. a switch that took effect keeps the pin in step

    @Test func switchKeepsPinInStepWhenUnifiedItemCannotBeDeleted() async throws {
        try await Sandbox.run { sb in
            try sb.putUnifiedSession(Acct.uni)
            try sb.saveAccount(Acct.std)
            try sb.saveAccount(Acct.pin)
            try Store.setPinned(Acct.std)
            sb.keychain.inject(.delete, service: Store.agyService, account: Store.agyUnifiedAccount)

            let outcome = try await Store.switchTo(email: Acct.pin)
            #expect(outcome.email == Acct.pin)
            #expect(outcome.leftovers.count == 1)
            #expect(outcome.leftovers.first?.contains("\(Store.agyService)/\(Store.agyUnifiedAccount)") == true)
            let warning = try #require(outcome.warning)
            #expect(warning.contains(Store.agyUnifiedAccount))

            #expect(try Store.readStandardSlot().idTokenEmail == Acct.pin)
            #expect(!sb.exists(Store.agyUnifiedFlagURL))
            #expect(Store.pinned() == Acct.pin)
            #expect(Store.slotEmail() == Acct.pin)
            // Cleanup went on past the failure.
            #expect(sb.hasUnified)
            #expect(!sb.exists(Store.agyUnifiedFileURL))
            #expect(!sb.exists(Store.agyLegacyFileURL))
        }
    }

    @Test func switchKeepsPinInStepWhenMirrorCannotBeRemoved() async throws {
        try await Sandbox.run { sb in
            try sb.touch(Store.agyUnifiedFlagURL)
            try sb.putUnified(Acct.uni)
            try sb.makeUndeletable(Store.agyUnifiedFileURL)
            defer { sb.unlock(Store.agyUnifiedFileURL) }
            try sb.touch(Store.agyLegacyFileURL, "{}")
            try sb.saveAccount(Acct.std)
            try sb.saveAccount(Acct.pin)
            try Store.setPinned(Acct.std)

            let outcome = try await Store.switchTo(email: Acct.pin)
            #expect(outcome.leftovers.count == 1)
            #expect(outcome.leftovers.first?.contains(Store.agyUnifiedFileURL.path) == true)
            #expect(outcome.warning?.contains(Store.agyUnifiedFileURL.path) == true)

            #expect(try Store.readStandardSlot().idTokenEmail == Acct.pin)
            #expect(!sb.exists(Store.agyUnifiedFlagURL))
            #expect(Store.pinned() == Acct.pin)
            #expect(Store.slotEmail() == Acct.pin)
            #expect(!sb.hasUnified)
            #expect(!sb.exists(Store.agyLegacyFileURL))
        }
    }

    @Test func switchFailsAndKeepsPinWhenMarkerCannotBeRemoved() async throws {
        try await Sandbox.run { sb in
            try sb.putUnifiedSession(Acct.uni)
            try sb.saveAccount(Acct.std)
            try sb.saveAccount(Acct.pin)
            try Store.setPinned(Acct.std)
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: sb.gemini.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sb.gemini.path) }

            await #expect(throws: (any Error).self) { try await Store.switchTo(email: Acct.pin) }
            #expect(Store.pinned() == Acct.std)
            #expect(Store.isUnifiedSessionActive)
            #expect(Store.slotEmail() == Acct.uni)
            #expect(sb.hasUnified)
        }
    }

    @Test func switchFailsAndKeepsPinWhenStandardSlotCannotBeWritten() async throws {
        try await Sandbox.run { sb in
            try sb.putUnifiedSession(Acct.uni)
            try sb.saveAccount(Acct.pin)
            try Store.setPinned(Acct.std)
            sb.keychain.inject(.set, service: Store.agyService, account: Store.agyAccount)
            let before = sb.snapshot()

            await #expect(throws: AgyxError.self) { try await Store.switchTo(email: Acct.pin) }
            #expect(sb.snapshot() == before)
        }
    }

    @Test func launchFallbackReportsLeftovers() async throws {
        try await Sandbox.run { sb in
            try sb.putStandard(Acct.std)
            try sb.touch(Store.agyUnifiedFlagURL)
            sb.keychain.inject(.delete, service: Store.agyService, account: Store.agyUnifiedAccount)
            let r = try await Store.ensureSlotReadyForLaunch()
            guard case .restoredStandardSlot(let email, nil, let leftovers) = r else {
                Issue.record("expected .restoredStandardSlot, got \(r)")
                return
            }
            #expect(email == Acct.std)
            #expect(leftovers.count == 1)
            #expect(Store.leftoverWarning(leftovers) != nil)
            #expect(!Store.isUnifiedSessionActive)
            #expect(Store.slotEmail() == Acct.std)
        }
    }
}
