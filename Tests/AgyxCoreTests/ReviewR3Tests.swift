import Foundation
import Testing
@testable import AgyxCore

/// Review r3 fixes: a drift restore's re-check gives way once its stamps show agy
/// reading the other slot (a unified sign-in that completed after the slot was
/// re-read), and the menu bar ignores changes to the slot agy does not read, so an
/// older agy session refreshing the standard slot does not clear a unified sign-in.
/// Part of the serialized `UnifiedSlotTests` suite.
extension UnifiedSlotTests {
    // MARK: 14. a creation stamp only vouches for the slot agy read

    @Test func createdOnlyMatchesTheSlotTheStampsSawActive() {
        let std = Keychain.Stamps(created: "cdat std", modified: "mdat std")
        let uni = Keychain.Stamps(created: "cdat uni", modified: "mdat uni")
        for stampsUnified in [false, true] {
            let stamps = Store.SlotStamps(standard: std, unifiedSession: stampsUnified, unified: uni)
            for stateUnified in [false, true] {
                let expected = stampsUnified != stateUnified ? nil : stateUnified ? uni.created : std.created
                #expect(stamps.created(of: .signedIn(email: Acct.std, unified: stateUnified)) == expected,
                        "stamps unified: \(stampsUnified), state unified: \(stateUnified)")
            }
            #expect(stamps.created(of: .missing(unifiedFlag: stampsUnified)) == nil)
            #expect(stamps.created(of: .unreadable(reason: "x", unifiedFlag: stampsUnified)) == nil)
        }
    }

    @Test func stampsTakenAfterUnifiedSignInDoNotVouchForStandardSlot() async throws {
        try await Sandbox.run { sb in
            try sb.putStandard(Acct.std)
            let observed = Store.slotState()
            #expect(observed == .signedIn(email: Acct.std, unified: false))
            #expect(Store.slotStamps().created(of: observed) != nil)

            try sb.putUnifiedSession(Acct.racer)
            let stamps = Store.slotStamps()
            #expect(stamps.unifiedSession)
            #expect(stamps.standard?.created != nil, "the standard slot is still there")
            #expect(stamps.created(of: observed) == nil)
        }
    }

    /// agy completes a unified sign-in right after the re-check read the standard slot
    /// and before it reads the stamps: they show the marker, so the restore gives way
    /// instead of clearing the new sign-in.
    @Test(arguments: Refresh.allCases)
    func driftRestoreGivesWayToUnifiedSignInDuringReCheck(_ refresh: Refresh) async throws {
        for entry in DriftEntry.allCases {
            try await Sandbox.run { sb in
                let (stamps, observed) = try DriftSlot.standard.setUp(sb)
                let refreshes = CallCounter()
                let signIns = CallCounter()
                Store.freshTokenOverride = { pin in
                    refreshes.hit()
                    // Armed now, so it follows the re-check's read of the standard slot.
                    sb.keychain.afterNextGet(service: Store.agyService, account: Store.agyAccount) {
                        signIns.hit()
                        do { try sb.putUnifiedSession(Acct.racer) } catch { Issue.record(error) }
                    }
                    if refresh == .fails { throw AgyxError.failed("offline") }
                    return Sandbox.token("fresh-\(pin)")
                }
                let attempts = sb.keychain.attempts

                #expect(await entry.restore(Acct.pin, observed: observed, stamps: stamps) == .superseded, "\(entry)")
                #expect(refreshes.count == 1, "\(entry)")
                #expect(signIns.count == 1, "\(entry): signed in between the re-check's reads")
                try Self.expectSignInKept(sb, email: Acct.racer, standard: Acct.std, pin: Acct.pin, since: attempts)
            }
        }
    }

    // MARK: 15. the menu bar only acts on the slot agy reads

    @Test func activeSlotChangedIgnoresTheSlotAgyDoesNotRead() {
        func item(_ created: Int, _ modified: Int) -> Keychain.Stamps {
            Keychain.Stamps(created: "cdat \(created)", modified: "mdat \(modified)")
        }
        func stamps(_ standard: Keychain.Stamps?, _ unifiedSession: Bool, _ unified: Keychain.Stamps?) -> Store.SlotStamps {
            Store.SlotStamps(standard: standard, unifiedSession: unifiedSession, unified: unified)
        }
        let uni = stamps(item(1, 1), true, item(2, 2))
        let std = stamps(item(1, 1), false, nil)
        let cases: [(name: String, previous: Store.SlotStamps?, now: Store.SlotStamps, changed: Bool)] = [
            ("unified: nothing changed", uni, uni, false),
            ("standard: nothing changed", std, std, false),
            // The slot agy does not read.
            ("unified: standard refreshed in place", uni, stamps(item(1, 3), true, item(2, 2)), false),
            ("unified: standard created anew", uni, stamps(item(3, 3), true, item(2, 2)), false),
            ("unified: standard removed", uni, stamps(nil, true, item(2, 2)), false),
            ("unified: standard appeared", stamps(nil, true, item(2, 2)), uni, false),
            ("standard: leftover unified item changed", stamps(item(1, 1), false, item(2, 2)),
             stamps(item(1, 1), false, item(2, 3)), false),
            ("standard: leftover unified item appeared", std, stamps(item(1, 1), false, item(2, 2)), false),
            // The slot agy reads.
            ("unified: unified refreshed in place", uni, stamps(item(1, 1), true, item(2, 3)), true),
            ("unified: unified created anew", uni, stamps(item(1, 1), true, item(3, 3)), true),
            ("unified: unified removed", uni, stamps(item(1, 1), true, nil), true),
            ("unified: unified appeared", stamps(item(1, 1), true, nil), uni, true),
            ("standard: standard refreshed in place", std, stamps(item(1, 2), false, nil), true),
            ("standard: standard created anew", std, stamps(item(3, 3), false, nil), true),
            ("standard: standard removed", std, stamps(nil, false, nil), true),
            ("standard: standard appeared", stamps(nil, false, nil), std, true),
            // agy moved to the other slot.
            ("marker appeared", std, stamps(item(1, 1), true, nil), true),
            ("marker appeared with its item", std, uni, true),
            ("marker removed", uni, std, true),
            ("marker removed, item left behind", uni, stamps(item(1, 1), false, item(2, 2)), true),
            ("no stamps before", nil, std, true),
        ]
        for c in cases {
            #expect(c.now.activeSlotChanged(from: c.previous) == c.changed, "\(c.name)")
        }
    }

    /// What the menu bar's second poll finds after agy signed in through its unified
    /// session as an account agyx has not saved.
    enum SecondPoll: String, CaseIterable, Sendable {
        /// An older agy session refreshes the standard slot, which agy no longer reads.
        case standardRefreshed
        /// An older agy session signs in again in the standard slot.
        case standardCreatedAnew
        /// Control: the unified session refreshes the slot agy reads.
        case unifiedRefreshed

        func happen(_ sb: Sandbox) throws {
            switch self {
            case .standardRefreshed:
                try sb.putStandard(Acct.pin)
            case .standardCreatedAnew:
                try sb.keychain.delete(service: Store.agyService, account: Store.agyAccount)
                try sb.putStandard(Acct.pin)
            case .unifiedRefreshed:
                try sb.putUnified(Acct.uni)
            }
        }

        var activeSlotChanged: Bool { self == .unifiedRefreshed }
        var isNewSignIn: Bool { self == .standardCreatedAnew }
    }

    /// What one poll of the menu bar did, with keepPinned on and `Acct.pin` saved and
    /// chosen, while agy uses an account agyx cannot import.
    enum Poll: Equatable {
        /// Only the slot agy does not read changed (or nothing did).
        case ignored
        /// A sign-in: left alone, as it cannot be imported.
        case newSignIn
        /// A running session's refresh: the chosen account was put back (or not).
        case drift(Store.RestoreOutcome)
    }

    /// One poll as `AppDelegate.watchLoop` and `slotChanged` take it; the returned
    /// stamps are the next poll's baseline, whatever changed.
    static func poll(since previous: Store.SlotStamps) async -> (Poll, Store.SlotStamps) {
        let stamps = Store.slotStamps()
        guard stamps.activeSlotChanged(from: previous) else { return (.ignored, stamps) }
        if stamps.isNewSignIn(since: previous) { return (.newSignIn, stamps) }
        let observed = Store.slotState()
        return (.drift(await Store.restorePinnedAfterDrift(Acct.pin, observed: observed, stamps: stamps)), stamps)
    }

    @Test(arguments: SecondPoll.allCases)
    func menuBarKeepsUnifiedSignInWhenOnlyStandardSlotChanges(_ second: SecondPoll) async throws {
        try await Sandbox.run { sb in
            // agyx put the chosen account in the standard slot, which an older agy
            // session keeps using.
            try sb.saveAccount(Acct.pin)
            try Store.setPinned(Acct.pin)
            try sb.putStandard(Acct.pin)
            let launch = Store.slotStamps()
            let refreshes = CallCounter()
            Store.freshTokenOverride = { pin in
                refreshes.hit()
                return Sandbox.token("fresh-\(pin)")
            }

            // Poll 1: agy signs in through its unified session as an unsaved account.
            try sb.putUnifiedSession(Acct.uni)
            let firstStamps = Store.slotStamps()
            #expect(firstStamps.activeSlotChanged(from: launch))
            #expect(firstStamps.isNewSignIn(since: launch))
            let (first, afterFirst) = await Self.poll(since: launch)
            #expect(first == .newSignIn)
            #expect(Store.slotState() == .signedIn(email: Acct.uni, unified: true))
            #expect(Store.pinned() == Acct.pin)

            // Poll 2.
            try second.happen(sb)
            let secondStamps = Store.slotStamps()
            #expect(secondStamps != afterFirst, "the stamps as a whole did change")
            #expect(secondStamps.activeSlotChanged(from: afterFirst) == second.activeSlotChanged)
            #expect(secondStamps.isNewSignIn(since: afterFirst) == second.isNewSignIn)
            let before = sb.snapshot()
            let attempts = sb.keychain.attempts
            let (result, afterSecond) = await Self.poll(since: afterFirst)

            guard second.activeSlotChanged else {
                // Left alone: no refresh of the chosen account, no write, the unified
                // sign-in, its marker and files intact, the choice unchanged.
                #expect(result == .ignored)
                #expect(refreshes.count == 0)
                #expect(sb.keychain.attempts == attempts)
                #expect(sb.snapshot() == before)
                #expect(Store.slotState() == .signedIn(email: Acct.uni, unified: true))
                #expect(sb.exists(Store.agyUnifiedFlagURL))
                #expect(sb.exists(Store.agyUnifiedFileURL))
                #expect(sb.exists(Store.agyLegacyFileURL))
                #expect(Store.pinned() == Acct.pin)

                // A later refresh of the slot agy reads is still noticed.
                try SecondPoll.unifiedRefreshed.happen(sb)
                let (third, _) = await Self.poll(since: afterSecond)
                #expect(third == .drift(.restored(Store.SwitchOutcome(email: Acct.pin))))
                #expect(refreshes.count == 1)
                return
            }
            // Control: the slot agy reads was refreshed in place, so the chosen account
            // is put back as before.
            #expect(result == .drift(.restored(Store.SwitchOutcome(email: Acct.pin))))
            #expect(refreshes.count == 1)
            #expect(Store.slotState() == .signedIn(email: Acct.pin, unified: false))
            #expect(!sb.exists(Store.agyUnifiedFlagURL))
            #expect(!sb.hasUnified)
            #expect(Store.pinned() == Acct.pin)
        }
    }
}
