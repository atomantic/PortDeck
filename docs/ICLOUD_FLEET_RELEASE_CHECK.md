# Two-phone iCloud Keychain release check

Run this manually before shipping fleet sync changes. Simulator tests cover merge and failure paths. Only signed devices can measure cross-device delivery. This document records a procedure, with no live measurements yet.

## Prepare a disposable fleet

- Use two unlocked physical iPhones A and B on automatic time with the same dedicated test Apple Account, iCloud Keychain enabled and the same signed PortDeck build and Keychain access group. Use the real persistent store. Disable demo, in-memory and removal fixtures. Start with empty local fleets and app sync off. Use fresh test devices or a clean lab baseline. Reinstalling alone can leave Keychain items behind.
- Prepare two distinct password-protected HTTPS PortOS instances X and Y on a test LAN, a second trusted HTTPS address for X with the same server identity, and a separate [Tailcat test instance](TAILCAT.md#pair-an-instance) T. Use unique disposable passwords. Confirm you can expire test sessions and change passwords on these hosts. Keep the old X address under lab control.
- Count only login and gated topology request outcomes on the host. Keep the other phone idle during each measurement. Never collect bodies, headers, URLs, cookies, tokens, account or device identifiers, IPs, Keychain dumps, screenshots or raw test logs. Use only the aliases above and artificial labels like X1 and X2 in notes.
- On A add X via **Fleet → + → Discover PortOS → Add to fleet** with local label X1. Pair T only on A. On B turn on **Settings → Sync fleet and passwords**. Check that neither appears. Never type or autofill X's password on B.

## Measure the first delivery

On B run the [read-only observer](#read-only-observer) below. At its first sample, start a stopwatch and immediately enable **Sync fleet and passwords** on A. Record the offsets to the first new profile item and first new password item on B separately. Either can arrive first. If both appear in one interval, record the order as unknown. A profile arriving alone must remain recoverable without manual password entry.

Once the observer finishes, open B normally, use **Settings → Sync now**, then pull to refresh **Fleet**. Record first visibility of X1 and first successful fresh login separately. These include any time spent in the observer. Leave A's session valid for this first check. B must perform its own successful `POST /api/auth/login` followed by a successful gated `GET /api/instances`. A session reused from A would bypass login. Health, a populated password field, and an app restart cannot prove credential delivery. Sessions persist locally across restarts.

For subsequent rounds, start timing at the save or reconnection. Use **Sync now** and refresh Fleet on the receiver every 15 seconds for up to five minutes. Sync now reconciles items already visible to this device. It cannot force iCloud delivery. Record last observation and mark outstanding delivery as **pending** at five minutes, then recheck later. Respect host rate limits. For each fresh login check, expire prior sessions on the test host first and require the same login and topology sequence without editing the receiving profile.

## Exercise changes and recovery

1. **Password.** Rotate X's password on the host. On A open **Fleet → X → Edit connection**, set **Local label** to X2, enter the new **PortOS password** and save. Keep **Server display name** unchanged. Require X2 and a fresh login on B. Record the authentication delay separately from the label change.
2. **Endpoint.** On A set X's **Endpoint** to the second address and the label to X3. Enter the current password after changing the address, then save. Check B has a single X3 with the new endpoint and can log in there. After reconciliation no further refresh should log in at the old address.
3. **Offline edits.** Add Y on A and wait for both phones to show it. Disable cellular and internet access on B while preserving LAN and DNS access to the hosts. Save label Y2 there. Save X4 on A. Editing requires reachable PortOS health and authentication. Restore internet on B, reconcile both ways and verify both edits survive on both phones without duplicates.
4. **Offline deletion.** Disconnect B completely. On A use **Fleet → Y2 → Remove instance → Remove from PortDeck** with sync enabled. Reconnect B and reconcile both ways. Expect Y absent on both after relaunch and two further syncs. A deletion record can remain in Keychain.
5. **Rejoin.** Add Y again on A and confirm its new profile reaches B. Turn off only the app sync toggle on B. Confirm B can still log in to X after expiring sessions. On A remove the new Y, rotate X's password again on its host and save X5 with that password. Sync A. Leave B online but opted out and verify it still shows X4 and Y. The system Keychain can receive changes while app reconciliation is off. Re-enable B, sync both twice and relaunch. Require X5, no Y and fresh logins on both phones. B's old local copy must never replace the newer password.
6. **Device boundaries.** T must still work only on A and never appear on B. In **Capture** on A send distinct synthetic markers to **Brain** and **Daily Log** on X. Sync both again. Check B has no copied draft or marker in Fleet. Reading a submission back from the shared server is separate from fleet sync. Check [the encoded profile fields](../PortDeck/Models/SyncedInstanceProfile.swift) and [Keychain writes](../PortDeck/Services/ICloudFleetSyncStore.swift) for the candidate build. Only connection metadata and deletion dates belong in profiles. Keep capture text, operator sessions and Tailcat material out. Run the observer's boundary check on both devices.
7. **Failed migration.** Use the isolated procedure below. For a naturally occurring toggle failure, record the stage and sanitized error category, check the prior setting and fresh login still work, clear the transient cause and retry the toggle. For an error while already enabled, retry **Sync now**. Require the error to clear and both phones to converge.

### Repeatable migration failure

First remove X and T as described under Cleanup. Keep the hosts and B available. Use a throwaway signed Debug copy on A. At the start of [`KeychainCredentialStore.writePassword`](../PortDeck/Services/KeychainCredentialStore.swift) temporarily insert this test fault, scoped to this build only.

```swift
#if DEBUG
if synchronizable && ProcessInfo.processInfo.arguments.contains("-fail-cloud-write") {
    throw CredentialStoreError.keychain(errSecInteractionNotAllowed)
}
#endif
```

With sync off on A, add a fresh direct X locally. Keep B opted in. Relaunch A with `-fail-cloud-write`, then enable sync. Require an error, the switch still off and a fresh login on A using the original local password. Relaunch without the argument and retry opt-in. Require the switch on and a single working X on B after reconciliation. Remove the temporary code. Mark this as an injected write failure. Airplane mode alone can still permit local Keychain writes.

## Read-only observer

In a disposable development checkout, add the following temporary Swift file to `PortDeckTests/` and run `xcodegen generate`. In Xcode run just `testArrival` on B in the signed hosted test target. No other fleet edits may occur during this sample. The observer compares only account attributes in memory against the initial baseline, including any existing deletion records. It never requests secret values. Run `testBoundaries` separately after rejoining, with only X present as a direct profile and Y's password removal propagated. Discard the file and local results afterward. Without this probe, report only UI and login times and mark item order unmeasured.

```swift
import Security
import XCTest

final class FleetDeliveryProbe: XCTestCase {
    private enum ProbeError: Error { case unavailable }

    private func accounts(_ suffix: String) throws -> Set<String> {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "net.shadowpuppet.PortDeck." + suffix,
            kSecAttrSynchronizable as String: true,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let rows = result as? [[String: Any]] else {
            throw ProbeError.unavailable
        }
        return try Set(rows.map { row in
            guard let key = row[kSecAttrAccount as String] as? String else {
                throw ProbeError.unavailable
            }
            return key
        })
    }

    func testArrival() async throws {
        let profiles = try accounts("icloud-fleet")
        let passwords = try accounts("portos-password")
        let start = ProcessInfo.processInfo.systemUptime
        for sample in 0...60 {
            if sample > 0 { try await Task.sleep(for: .seconds(5)) }
            let p = try accounts("icloud-fleet").subtracting(profiles)
            let w = try accounts("portos-password").subtracting(passwords)
            let seconds = Int(ProcessInfo.processInfo.systemUptime - start)
            print(seconds, "profile", !p.isEmpty, "password", !w.isEmpty)
            guard p.count <= 1, w.count <= 1 else { return XCTFail("Unexpected items") }
            if !p.isEmpty && p == w { return }
        }
        throw XCTSkip("Delivery pending or unmatched items")
    }

    func testBoundaries() throws {
        XCTAssertTrue(try accounts("portos-session").isEmpty)
        XCTAssertTrue(try accounts("tailcat").isEmpty)
        XCTAssertEqual(try accounts("portos-password").count, 1)
    }
}
```

## Redacted evidence

Copy one row per phase. Record elapsed seconds from that phase's start. Use `unmeasured` when a value was unobserved. Presence alone cannot date updates to an existing item.

```text
Build ___    iOS A/B ___    network condition ___    sample interval ___
Phase | direction | profile item s | password item s | Fleet s | fresh login + topology s | pass/fail/pending/blocked | sanitized observation
___   | ___       | ___            | ___             | ___     | ___                      | ___                       | ___
T only on A ___    session/Tailcat boundary probe ___    capture check ___
Migration fault (injected/observed) ___    preference retained ___    retry ___
Delayed recheck elapsed/result ___    regression test ___    cleanup ___
```

For an ordering failure, preserve only the event order and relative times. Reproduce them with synthetic UUIDs and the in-memory Keychain client in [credential workflow tests](../PortDeckTests/KeychainCredentialStoreTests.swift) or [fleet merge tests](../PortDeckTests/ICloudFleetSyncStoreTests.swift). Assert the failing intermediate state and final convergence across repeated syncs before and after fixing it. Rerun the device phase. Keep the observer out of CI.

## Cleanup

With both phones online and sync enabled remove remaining direct hosts on one, then reconcile and verify absence on both. Remove T locally on A. Turn off app sync on both. Revoke all test sessions, rotate disposable secrets, destroy the test hosts including Tailcat ingress and delete synthetic captures. Local removal does not revoke a Tailcat capability. Opting out leaves cloud items available, including deletion records, and the device identity can persist. Retire or reset the dedicated lab environment per its retention policy. Discard temporary builds, probes and logs. Retain only the redacted evidence.
