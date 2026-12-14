import Foundation
import Testing
@testable import AgyxCore

/// agy 1.5.30 unified-session compatibility. Every test runs against a temporary
/// ~/.gemini, a temporary ~/.config/agyx and an in-memory keychain (see `Sandbox`);
/// the suite is serialized because Store's injection points are process-wide.
@Suite(.serialized)
struct UnifiedSlotTests {
    // MARK: 1. AgySlot JSON

    @Test func standardSlotJSONHasNoUnifiedFields() throws {
        let slot = AgySlot(token: Sandbox.token("a"), authMethod: "consumer", idTokenEmail: "a@x.com", writerID: "w")
        let obj = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(slot)) as? [String: Any])
        #expect(Set(obj.keys) == ["token", "auth_method", "id_token_email", "writer_id"])
        let back = try JSONDecoder().decode(AgySlot.self, from: JSONEncoder().encode(slot))
        #expect(back.unified == nil)
        #expect(back.userTier == nil)
        #expect(back.idTokenEmail == "a@x.com")
    }

    @Test func unifiedSlotJSONDecodes() throws {
        let json = """
        {"token":{"access_token":"ya29.x","token_type":"Bearer","refresh_token":"1//r","expiry":"2026-12-14T10:00:00.123456789+09:00"},
         "auth_method":"consumer","id_token_email":"u@x.com","unified":true,"user_tier":"g1-pro-tier","writer_id":"abc"}
        """
        let s = try JSONDecoder().decode(AgySlot.self, from: Data(json.utf8))
        #expect(s.unified == true)
        #expect(s.userTier == "g1-pro-tier")
        #expect(s.idTokenEmail == "u@x.com")
        #expect(s.token.refreshToken == "1//r")
        #expect(s.token.expiry != nil)
        let again = try JSONSerialization.jsonObject(with: JSONEncoder().encode(s)) as? [String: Any]
        #expect(again?["unified"] as? Bool == true)
        #expect(again?["user_tier"] as? String == "g1-pro-tier")
    }

    // MARK: 2. writeSlot clears the unified slot

    @Test func writeSlotWritesStandardAndClearsUnified() async throws {
        try await Sandbox.run { sb in
            try sb.putUnifiedSession("old@x.com")
            #expect(Store.isUnifiedSessionActive)

            let outcome = try Store.writeSlot(email: "new@x.com", token: Sandbox.token("new"))
            #expect(outcome == Store.SwitchOutcome(email: "new@x.com"))
            #expect(outcome.warning == nil)

            #expect(!Store.isUnifiedSessionActive)
            #expect(!sb.exists(Store.agyUnifiedFlagURL))
            #expect(!sb.exists(Store.agyUnifiedFileURL))
            #expect(!sb.exists(Store.agyLegacyFileURL))
            #expect(!sb.hasUnified)
            let s = try Store.readStandardSlot()
            #expect(s.idTokenEmail == "new@x.com")
            #expect(s.authMethod == "consumer")
            #expect(s.unified == nil)
            #expect(Store.slotEmail() == "new@x.com")
        }
    }

    @Test func clearUnifiedSlotIgnoresMissingPieces() async throws {
        try await Sandbox.run { sb in
            #expect(try Store.clearUnifiedSlot().isEmpty)
            try sb.touch(Store.agyUnifiedFlagURL)
            #expect(try Store.clearUnifiedSlot().isEmpty)
            #expect(!Store.isUnifiedSessionActive)
        }
    }

    @Test func clearUnifiedSlotReportsPermissionErrors() async throws {
        try await Sandbox.run { sb in
            try sb.touch(Store.agyUnifiedFlagURL)
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: sb.gemini.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sb.gemini.path) }
            #expect(throws: (any Error).self) { try Store.clearUnifiedSlot() }
            #expect(throws: (any Error).self) { try Store.writeSlot(email: "a@x.com", token: Sandbox.token("a")) }
            #expect(Store.isUnifiedSessionActive)
        }
    }

    // MARK: 3. readSlot follows the marker

    @Test func readSlotUsesUnifiedSlotWhileMarkerExists() async throws {
        try await Sandbox.run { sb in
            try sb.putStandard("std@x.com")
            #expect(Store.slotEmail() == "std@x.com")

            try sb.putUnifiedSession("uni@x.com")
            let s = try Store.readSlot()
            #expect(s.idTokenEmail == "uni@x.com")
            #expect(s.unified == true)
            #expect(Store.slotEmail() == "uni@x.com")
            #expect(try Store.readStandardSlot().idTokenEmail == "std@x.com")
        }
    }

    @Test func danglingMarkerReadsAsSignedOut() async throws {
        try await Sandbox.run { sb in
            try sb.putStandard("std@x.com")
            try sb.touch(Store.agyUnifiedFlagURL)
            #expect(Store.slotEmail() == nil)
            do {
                _ = try Store.readSlot()
                Issue.record("readSlot should fail under a dangling unified marker")
            } catch AgyxError.notFound(let msg) {
                #expect(msg.contains(Store.agyUnifiedAccount))
            }
            // The standard slot is still there, just not what agy uses.
            #expect(try Store.readStandardSlot().idTokenEmail == "std@x.com")
        }
    }

    // MARK: 4. importSlot refuses unified sign-ins

    @Test func importSlotRefusesUnifiedSession() async throws {
        try await Sandbox.run { sb in
            try sb.putUnifiedSession("uni@x.com")
            do {
                try Store.importSlot(alias: nil)
                Issue.record("importSlot should refuse a unified-session slot")
            } catch {
                #expect("\(error)".contains("agyx add --hint uni@x.com"))
            }
            #expect(try Store.accounts().isEmpty)
            #expect(!sb.keychain.has(service: Store.service, account: "uni@x.com"))
        }
    }

    @Test func importSlotRefusesSlotMarkedUnified() async throws {
        try await Sandbox.run { sb in
            // A unified-format slot found in the standard item (no marker).
            let slot = AgySlot(token: Sandbox.token("u"), authMethod: "consumer", idTokenEmail: "u@x.com",
                               writerID: "w", unified: true)
            try sb.keychain.set(service: Store.agyService, account: Store.agyAccount,
                                value: String(decoding: try JSONEncoder().encode(slot), as: UTF8.self))
            #expect(throws: AgyxError.self) { try Store.importSlot(alias: nil) }
            #expect(try Store.accounts().isEmpty)
        }
    }

    @Test func importSlotStillImportsStandardSlot() async throws {
        try await Sandbox.run { sb in
            try sb.putStandard("std@x.com")
            #expect(try Store.importSlot(alias: "s") == "std@x.com")
            #expect(try Store.accounts().map(\.email) == ["std@x.com"])
            #expect(try Store.token(for: "std@x.com").refreshToken == "rt-std@x.com")
        }
    }

    // MARK: 5. ensureSlotReadyForLaunch

    @Test func launchLeavesUsableStandardSlotAlone() async throws {
        try await Sandbox.run { sb in
            try sb.putStandard("std@x.com")
            try sb.saveAccount("pin@x.com")
            try Store.setPinned("pin@x.com")
            let before = sb.keychain.mutations
            let r = try await Store.ensureSlotReadyForLaunch()
            #expect(r == .none)
            #expect(sb.keychain.mutations == before)
            #expect(Store.slotEmail() == "std@x.com")
        }
    }

    @Test func launchLeavesUsableUnifiedSessionAlone() async throws {
        try await Sandbox.run { sb in
            try sb.putUnifiedSession("uni@x.com")
            try sb.saveAccount("pin@x.com")
            try Store.setPinned("pin@x.com")
            let before = sb.keychain.mutations
            let r = try await Store.ensureSlotReadyForLaunch()
            #expect(r == .none)
            #expect(sb.keychain.mutations == before)
            #expect(Store.isUnifiedSessionActive)
            #expect(sb.exists(Store.agyUnifiedFileURL))
            #expect(Store.slotEmail() == "uni@x.com")
        }
    }

    @Test func launchRepairsDanglingMarkerWithPin() async throws {
        try await Sandbox.run { sb in
            try sb.putStandard("std@x.com")
            try sb.touch(Store.agyUnifiedFlagURL)
            try sb.saveAccount("pin@x.com")
            try Store.setPinned("pin@x.com")
            // No freshTokenOverride: the saved token is fresh, so no network is used.
            let r = try await Store.ensureSlotReadyForLaunch()
            #expect(r == .switchedToPin(Store.SwitchOutcome(email: "pin@x.com")))
            #expect(!Store.isUnifiedSessionActive)
            #expect(Store.slotEmail() == "pin@x.com")
            #expect(try Store.readStandardSlot().token.accessToken == "at-saved-pin@x.com")
        }
    }

    @Test func launchRepairsEmptySlotWithPin() async throws {
        try await Sandbox.run { sb in
            try sb.saveAccount("pin@x.com")
            try Store.setPinned("pin@x.com")
            let r = try await Store.ensureSlotReadyForLaunch()
            #expect(r == .switchedToPin(Store.SwitchOutcome(email: "pin@x.com")))
            #expect(Store.slotEmail() == "pin@x.com")
        }
    }

    @Test func launchFallsBackToStandardSlotWithoutPin() async throws {
        try await Sandbox.run { sb in
            try sb.putStandard("std@x.com")
            try sb.touch(Store.agyUnifiedFlagURL)
            try sb.touch(Store.agyUnifiedFileURL)
            let r = try await Store.ensureSlotReadyForLaunch()
            #expect(r == .restoredStandardSlot(email: "std@x.com", pinError: nil, leftovers: []))
            #expect(!Store.isUnifiedSessionActive)
            #expect(!sb.exists(Store.agyUnifiedFileURL))
            #expect(Store.slotEmail() == "std@x.com")
        }
    }

    @Test func launchIgnoresPinThatIsNotSaved() async throws {
        try await Sandbox.run { sb in
            try sb.putStandard("std@x.com")
            try sb.touch(Store.agyUnifiedFlagURL)
            try Store.setPinned("gone@x.com")
            let r = try await Store.ensureSlotReadyForLaunch()
            #expect(r == .restoredStandardSlot(email: "std@x.com", pinError: nil, leftovers: []))
            #expect(Store.slotEmail() == "std@x.com")
        }
    }

    @Test func launchFallsBackWhenPinCannotBeRefreshed() async throws {
        try await Sandbox.run { sb in
            try sb.putStandard("std@x.com")
            try sb.touch(Store.agyUnifiedFlagURL)
            try sb.saveAccount("pin@x.com")
            try Store.setPinned("pin@x.com")
            Store.freshTokenOverride = { _ in throw AgyxError.failed("offline") }
            let r = try await Store.ensureSlotReadyForLaunch()
            #expect(r == .restoredStandardSlot(email: "std@x.com", pinError: "offline", leftovers: []))
            #expect(Store.slotEmail() == "std@x.com")
        }
    }

    @Test func launchReportsPinFailureWithNothingToFallBackTo() async throws {
        try await Sandbox.run { sb in
            try sb.touch(Store.agyUnifiedFlagURL)
            try sb.saveAccount("pin@x.com")
            try Store.setPinned("pin@x.com")
            Store.freshTokenOverride = { _ in throw AgyxError.failed("offline") }
            await #expect(throws: AgyxError.self) { try await Store.ensureSlotReadyForLaunch() }
            #expect(Store.isUnifiedSessionActive)
        }
    }

    @Test func launchWithNothingSavedIsUnresolved() async throws {
        try await Sandbox.run { sb in
            let r = try await Store.ensureSlotReadyForLaunch()
            #expect(r == .unresolved)
            #expect(sb.keychain.mutations == 0)
        }
    }

    // MARK: 6. slotStamps

    @Test func slotStampsTrackMarkerAndUnifiedSlot() async throws {
        try await Sandbox.run { sb in
            try sb.putStandard("std@x.com")
            let s0 = Store.slotStamps()
            #expect(!s0.unifiedSession)
            #expect(s0.unified == nil)
            #expect(s0.isNewSignIn(since: nil))
            #expect(Store.slotStamps() == s0)

            // Standard token refresh: changed, not a sign-in.
            try sb.putStandard("std@x.com")
            let s1 = Store.slotStamps()
            #expect(s1 != s0)
            #expect(!s1.isNewSignIn(since: s0))

            // Marker appears (even before its item): a sign-in.
            try sb.touch(Store.agyUnifiedFlagURL)
            let s2 = Store.slotStamps()
            #expect(s2 != s1)
            #expect(s2.unifiedSession)
            #expect(s2.unified == nil)
            #expect(s2.isNewSignIn(since: s1))

            // Unified item created: a sign-in.
            try sb.putUnified("uni@x.com")
            let s3 = Store.slotStamps()
            #expect(s3 != s2)
            #expect(s3.unified != nil)
            #expect(s3.isNewSignIn(since: s2))

            // Unified token refresh: changed, not a sign-in.
            try sb.putUnified("uni@x.com")
            let s4 = Store.slotStamps()
            #expect(s4 != s3)
            #expect(!s4.isNewSignIn(since: s3))

            // Marker removed: changed, not a sign-in; unified item no longer watched.
            try FileManager.default.removeItem(at: Store.agyUnifiedFlagURL)
            let s5 = Store.slotStamps()
            #expect(s5 != s4)
            #expect(!s5.unifiedSession)
            #expect(s5.unified == nil)
            #expect(!s5.isNewSignIn(since: s4))
        }
    }

    @Test func switchingClearsMarkerSeenByStamps() async throws {
        try await Sandbox.run { sb in
            try sb.putUnifiedSession("uni@x.com")
            try sb.saveAccount("a@x.com")
            let before = Store.slotStamps()
            #expect(try await Store.switchTo(email: "a@x.com").leftovers.isEmpty)
            let after = Store.slotStamps()
            #expect(!after.unifiedSession)
            #expect(after != before)
            #expect(Store.pinned() == "a@x.com")
            #expect(Store.slotEmail() == "a@x.com")
        }
    }

    // MARK: isolation

    @Test func sandboxNeverPointsAtRealLocations() async throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        try await Sandbox.run { sb in
            #expect(Store.keychain is MemoryKeychain)
            #expect(!Store.agyGeminiDir.standardizedFileURL.path.hasPrefix(home + "/.gemini"))
            #expect(!Store.configDir.standardizedFileURL.path.hasPrefix(home + "/.config"))
            #expect(Store.agyUnifiedFlagURL.path.hasPrefix(sb.root.path))
        }
        #expect(Store.keychain is SystemKeychain)
        #expect(Store.agyGeminiDir == FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini"))
    }
}
