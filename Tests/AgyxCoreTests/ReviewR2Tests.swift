import Foundation
import Testing
@testable import AgyxCore

/// Review r2 fixes: automatic restores give way to a new sign-in even as the account
/// agy already uses (its keychain item is created anew), a switch makes sure the
/// choice can be saved before it touches agy, and a switch that took effect reports
/// a choice it then could not save along with its other leftovers instead of failing.
/// Part of the serialized `UnifiedSlotTests` suite.
extension UnifiedSlotTests {
    // MARK: 11. the test keychain tells a recreated item from a rewritten one

    @Test func memoryKeychainTellsRecreatedItemFromRewrite() throws {
        let kc = MemoryKeychain()
        let (s, a) = (Store.agyService, Store.agyUnifiedAccount)
        try kc.set(service: s, account: a, value: "signed in")
        let first = try #require(kc.stamps(service: s, account: a))
        try kc.set(service: s, account: a, value: "token refreshed")
        let rewritten = try #require(kc.stamps(service: s, account: a))
        #expect(rewritten.created == first.created)
        #expect(rewritten.modified != first.modified)
        try kc.delete(service: s, account: a)
        #expect(kc.stamps(service: s, account: a) == nil)
        try kc.set(service: s, account: a, value: "token refreshed")
        let recreated = try #require(kc.stamps(service: s, account: a))
        #expect(recreated.created != first.created)
    }

    // MARK: 12. drift restores give way to a new sign-in as the same account

    /// The slot agy reads when the menu bar finds another account in it.
    enum DriftSlot: String, CaseIterable, Sendable {
        case standard, unified

        var isUnified: Bool { self == .unified }
        var item: String { isUnified ? Store.agyUnifiedAccount : Store.agyAccount }
        /// The account a running agy session refreshed into this slot.
        var other: String { isUnified ? Acct.uni : Acct.std }

        /// agy signs in as `other`: the item is created (when it is not there).
        func signIn(_ sb: Sandbox) throws {
            switch self {
            case .standard: try sb.putStandard(other)
            case .unified: try sb.putUnifiedSession(other)
            }
        }

        /// A running agy session refreshes `other`'s token: the item is rewritten.
        func refreshToken(_ sb: Sandbox) throws {
            switch self {
            case .standard: try sb.putStandard(other)
            case .unified: try sb.putUnified(other)
            }
        }

        /// `Acct.pin` is saved and chosen; agy's standard slot holds `Acct.std` and,
        /// for `.unified`, its unified session `Acct.uni`. Returns what the menu bar
        /// sees, in its order: the stamps, then the state.
        func setUp(_ sb: Sandbox) throws -> (stamps: Store.SlotStamps, observed: Store.SlotState) {
            try sb.putStandard(Acct.std)
            if isUnified { try sb.putUnifiedSession(Acct.uni) }
            try sb.saveAccount(Acct.pin)
            try Store.setPinned(Acct.pin)
            let stamps = Store.slotStamps()
            let observed = Store.slotState()
            #expect(observed == .signedIn(email: other, unified: isUnified))
            #expect(stamps.created(of: observed) != nil)
            return (stamps, observed)
        }
    }

    /// The two ways into the menu bar's drift restore.
    enum DriftEntry: String, CaseIterable, Sendable {
        /// What the menu bar calls, with the stamps it polled.
        case afterDrift
        /// The creation time taken from those stamps, passed on directly.
        case ifUnchanged

        func restore(_ pin: String, observed: Store.SlotState, stamps: Store.SlotStamps) async -> Store.RestoreOutcome {
            switch self {
            case .afterDrift:
                await Store.restorePinnedAfterDrift(pin, observed: observed, stamps: stamps)
            case .ifUnchanged:
                await Store.restorePinnedIfUnchanged(pin, observed: observed,
                                                     observedCreated: stamps.created(of: observed), pinWas: pin)
            }
        }
    }

    @Test(arguments: DriftSlot.allCases, Refresh.allCases)
    func driftRestoreGivesWayToSameAccountSignInDuringRefresh(_ slot: DriftSlot, _ refresh: Refresh) async throws {
        for entry in DriftEntry.allCases {
            try await Sandbox.run { sb in
                let (stamps, observed) = try slot.setUp(sb)
                let standardBefore = sb.keychain.raw(service: Store.agyService, account: Store.agyAccount)
                let counter = CallCounter()
                Store.freshTokenOverride = { pin in
                    counter.hit()
                    // agy signs out and in again as the account it already used.
                    try sb.keychain.delete(service: Store.agyService, account: slot.item)
                    try slot.signIn(sb)
                    if refresh == .fails { throw AgyxError.failed("offline") }
                    return Sandbox.token("fresh-\(pin)")
                }
                let attempts = sb.keychain.attempts

                #expect(await entry.restore(Acct.pin, observed: observed, stamps: stamps) == .superseded, "\(entry)")
                #expect(counter.count == 1, "\(entry)")
                // The new sign-in is kept as agy left it.
                #expect(Store.slotState() == observed, "\(entry)")
                let created = try #require(Store.slotStamps().created(of: observed), "\(entry)")
                #expect(created != stamps.created(of: observed), "\(entry): the item agy created anew")
                #expect(Array(sb.keychain.attempts.dropFirst(attempts.count))
                        == ["delete \(Store.agyService)/\(slot.item)", "set \(Store.agyService)/\(slot.item)"],
                        "\(entry): only agy's own sign-in")
                #expect(Store.pinned() == Acct.pin, "\(entry)")
                if slot.isUnified {
                    #expect(sb.exists(Store.agyUnifiedFlagURL), "\(entry)")
                    #expect(sb.exists(Store.agyUnifiedFileURL), "\(entry)")
                    #expect(sb.exists(Store.agyLegacyFileURL), "\(entry)")
                    #expect(sb.keychain.raw(service: Store.agyService, account: Store.agyAccount) == standardBefore,
                            "\(entry): standard slot not written")
                } else {
                    #expect(!sb.exists(Store.agyUnifiedFlagURL), "\(entry)")
                    #expect(!sb.hasUnified, "\(entry)")
                }
            }
        }
    }

    /// What the creation check must let through: the slot was only refreshed again.
    @Test(arguments: DriftSlot.allCases)
    func driftRestoreStillRestoresAfterInPlaceRefresh(_ slot: DriftSlot) async throws {
        for entry in DriftEntry.allCases {
            try await Sandbox.run { sb in
                let (stamps, observed) = try slot.setUp(sb)
                Store.freshTokenOverride = { pin in
                    try slot.refreshToken(sb)
                    return Sandbox.token("fresh-\(pin)")
                }

                #expect(await entry.restore(Acct.pin, observed: observed, stamps: stamps)
                        == .restored(Store.SwitchOutcome(email: Acct.pin)), "\(entry)")
                #expect(Store.slotState() == .signedIn(email: Acct.pin, unified: false), "\(entry)")
                #expect(!sb.exists(Store.agyUnifiedFlagURL), "\(entry)")
                #expect(!sb.hasUnified, "\(entry)")
                #expect(Store.pinned() == Acct.pin, "\(entry)")
            }
        }
    }

    /// Stamps without the item the state was read from prove nothing: left alone,
    /// without even refreshing the token.
    @Test func driftRestoreLeavesSlotAloneWhenStampsMissItsItem() async throws {
        enum Gap: CaseIterable { case markerAppeared, stampsFailed }
        for gap in Gap.allCases {
            try await Sandbox.run { sb in
                try sb.putStandard(Acct.std)
                try sb.saveAccount(Acct.pin)
                try Store.setPinned(Acct.pin)
                let stamps: Store.SlotStamps
                switch gap {
                case .markerAppeared:
                    stamps = Store.slotStamps()
                    // agy signs in between the menu bar's two reads.
                    try sb.putUnifiedSession(Acct.racer)
                case .stampsFailed:
                    sb.keychain.inject(.stamps, service: Store.agyService, account: Store.agyAccount)
                    stamps = Store.slotStamps()
                    sb.keychain.clearFaults()
                }
                let observed = Store.slotState()
                #expect(observed.email != nil, "\(gap)")
                #expect(stamps.created(of: observed) == nil, "\(gap)")
                let counter = CallCounter()
                Store.freshTokenOverride = { pin in counter.hit(); return Sandbox.token("fresh-\(pin)") }
                let before = sb.snapshot()
                let attempts = sb.keychain.attempts

                #expect(await Store.restorePinnedAfterDrift(Acct.pin, observed: observed, stamps: stamps) == .superseded,
                        "\(gap)")
                #expect(counter.count == 0, "\(gap)")
                #expect(sb.keychain.attempts == attempts, "\(gap)")
                #expect(sb.snapshot() == before, "\(gap)")
            }
        }
    }

    @Test(arguments: DriftSlot.allCases, Refresh.allCases)
    func driftRestoreGivesWayWhenItemStampCannotBeReadAgain(_ slot: DriftSlot, _ refresh: Refresh) async throws {
        try await Sandbox.run { sb in
            let (stamps, observed) = try slot.setUp(sb)
            Store.freshTokenOverride = { pin in
                sb.keychain.inject(.stamps, service: Store.agyService, account: slot.item)
                if refresh == .fails { throw AgyxError.failed("offline") }
                return Sandbox.token("fresh-\(pin)")
            }
            let before = sb.snapshot()
            let attempts = sb.keychain.attempts

            #expect(await Store.restorePinnedAfterDrift(Acct.pin, observed: observed, stamps: stamps) == .superseded)
            #expect(sb.keychain.attempts == attempts)
            #expect(sb.snapshot() == before)
        }
    }

    // MARK: 13. the choice is saved with the switch, or the switch says it was not

    /// The config directory's files (a temporary pin left behind would show).
    static func configFiles(_ sb: Sandbox) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: sb.config.path).sorted()
    }

    /// Makes the pin impossible to replace (immutable: rename(2) over it fails with
    /// EPERM), while its directory stays writable. Undo with `unlockPin()`.
    static func lockPin() throws {
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: Store.pinURL.path)
    }

    static func unlockPin() {
        try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: Store.pinURL.path)
    }

    static func makeConfigReadOnly(_ sb: Sandbox) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: sb.config.path)
    }

    static func makeConfigWritable(_ sb: Sandbox) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sb.config.path)
    }

    @Test func switchFailsBeforeTouchingAgyWhenChoiceCannotBeSaved() async throws {
        try await Sandbox.run { sb in
            let (a, b) = (Acct.std, Acct.pin)
            try sb.putStandard(a)
            try sb.putUnifiedSession(Acct.uni)
            try sb.saveAccount(a)
            try sb.saveAccount(b)
            try Store.setPinned(a)
            Store.freshTokenOverride = { pin in Sandbox.token("fresh-\(pin)") }
            let files = try Self.configFiles(sb)
            let before = sb.snapshot()
            let attempts = sb.keychain.attempts
            try Self.makeConfigReadOnly(sb)
            defer { Self.makeConfigWritable(sb) }

            let error = await #expect(throws: AgyxError.self) { try await Store.switchTo(email: b) }
            #expect(error?.description.contains(sb.config.path) == true, "\(String(describing: error))")
            #expect(sb.keychain.attempts == attempts, "no keychain write or delete")
            #expect(sb.snapshot() == before, "marker, unified item, mirrors, standard slot and pin kept")
            #expect(Store.slotState() == .signedIn(email: Acct.uni, unified: true))
            #expect(Store.pinned() == a)
            #expect(try Self.configFiles(sb) == files, "no temporary file left")
        }
    }

    @Test func menuBarRepairFailsBeforeTouchingAgyWhenChoiceCannotBeSaved() async throws {
        try await Sandbox.run { sb in
            try sb.putStandard(Acct.std)
            try sb.touch(Store.agyUnifiedFlagURL)
            try sb.saveAccount(Acct.pin)
            try Store.setPinned(Acct.pin)
            Store.freshTokenOverride = { pin in Sandbox.token("fresh-\(pin)") }
            let before = sb.snapshot()
            let attempts = sb.keychain.attempts
            try Self.makeConfigReadOnly(sb)
            defer { Self.makeConfigWritable(sb) }

            let r = await Store.autoRepairPinnedIfMissing()
            guard case .attempted(.failed(let e)) = r else {
                Issue.record("expected .attempted(.failed), got \(r)")
                return
            }
            #expect(e.contains(sb.config.path))
            #expect(sb.keychain.attempts == attempts)
            #expect(sb.snapshot() == before)
        }
    }

    @Test func switchThatTookEffectReportsChoiceItCouldNotSave() async throws {
        try await Sandbox.run { sb in
            let (a, b) = (Acct.std, Acct.pin)
            try sb.putUnifiedSession(Acct.uni)
            try sb.saveAccount(a)
            try sb.saveAccount(b)
            try Store.setPinned(a)
            sb.keychain.inject(.delete, service: Store.agyService, account: Store.agyUnifiedAccount)
            Store.freshTokenOverride = { pin in Sandbox.token("fresh-\(pin)") }
            let files = try Self.configFiles(sb)
            try Self.lockPin()
            defer { Self.unlockPin() }

            let outcome = try await Store.switchTo(email: b)
            #expect(outcome.email == b)
            try #require(outcome.leftovers.count == 2, "\(outcome.leftovers)")
            #expect(outcome.leftovers[0].contains("\(Store.agyService)/\(Store.agyUnifiedAccount)"))
            let pinItem = outcome.leftovers[1]
            #expect(pinItem.contains("could not save \(b) as the chosen account"))
            #expect(pinItem.contains("still has \(a) chosen"))
            #expect(pinItem.contains(Store.pinURL.path))
            let warning = try #require(outcome.warning)
            #expect(warning.hasPrefix("agy now starts as \(b), but "))
            for item in outcome.leftovers { #expect(warning.contains(item)) }

            // The switch stands: agy starts as b and its old unified session is off.
            #expect(Store.slotState() == .signedIn(email: b, unified: false))
            #expect(try Store.readStandardSlot().idTokenEmail == b)
            #expect(!sb.exists(Store.agyUnifiedFlagURL))
            #expect(!sb.exists(Store.agyUnifiedFileURL))
            #expect(!sb.exists(Store.agyLegacyFileURL))
            #expect(sb.hasUnified, "the item that could not be deleted")
            #expect(Store.pinned() == a, "the choice that could not be saved")
            #expect(try Self.configFiles(sb) == files, "no temporary file left")
        }
    }

    /// Automatic restores put back the account the pin already names, so a pin that
    /// cannot be rewritten changes nothing: restored, neither failed nor warned about.
    @Test func automaticRestoresSucceedWhenPinCannotBeRewritten() async throws {
        enum Entry: CaseIterable { case menuBar, launch }
        for entry in Entry.allCases {
            try await Sandbox.run { sb in
                try sb.putStandard(Acct.std)
                try sb.touch(Store.agyUnifiedFlagURL)
                try sb.saveAccount(Acct.pin)
                try Store.setPinned(Acct.pin)
                Store.freshTokenOverride = { pin in Sandbox.token("fresh-\(pin)") }
                let files = try Self.configFiles(sb)
                try Self.lockPin()
                defer { Self.unlockPin() }

                let expected = Store.SwitchOutcome(email: Acct.pin)
                switch entry {
                case .menuBar:
                    #expect(await Store.autoRepairPinnedIfMissing() == .attempted(.restored(expected)))
                case .launch:
                    #expect(try await Store.ensureSlotReadyForLaunch() == .switchedToPin(expected))
                }
                #expect(Store.slotState() == .signedIn(email: Acct.pin, unified: false), "\(entry)")
                #expect(!sb.exists(Store.agyUnifiedFlagURL), "\(entry)")
                #expect(Store.pinned() == Acct.pin, "\(entry)")
                #expect(try Self.configFiles(sb) == files, "\(entry): no temporary file left")
            }
        }
    }
}
