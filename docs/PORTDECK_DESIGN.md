# PortDeck product and client design

## Product stance

PortDeck is the pocket control surface for a user's private PortOS fleet. The phone is not another PortOS web client and not a recording archive. It does the jobs a phone is unusually good at:

- remembering several tailnet-reachable PortOS homes;
- choosing exactly where a capture or action runs;
- accepting fast typed or dictated input;
- exposing small, safe native forms for PortOS actions;
- offering phone-first MeatSpace POST multiplication practice with an optional local reminder.

The server remains authoritative for federation, action definitions, Brain data, Daily Logs, and POST progress. PortDeck stores connection metadata, the active-target preference, and credentials—not a competing copy of PortOS content. Those connection profiles and credentials are local by default and may be synchronized through iCloud Keychain only when the user opts in.

## Information architecture

| Surface | Job | Source of truth |
| --- | --- | --- |
| Fleet | Connect, identify, select, and manage PortOS instances and federation peers; open companion tools | SwiftData profiles + `/api/system/health` + `/api/instances` |
| Remote Desktop | View and control one configured machine without exposing another client credential | `/api/remote-desktop/*` + short-lived noVNC/RFB bridge |
| Review Hub | Triage and snooze an instance's review items | `/api/review/queue*` |
| POST Practice | Phone-first multiplication drills, a 30-day count, and an optional daily reminder | `/api/meatspace/post/*` + local notifications |
| Media Jobs | Monitor an instance's media job queue | `/api/media-jobs/*` |
| Capture | Send text or device-transcribed speech to Brain or Daily Log | `/api/palette/action/*` + `/api/brain/daily-log/*` |
| Brain Review | Resolve Brain inbox items that need review | `/api/brain/inbox*` |
| Daily Log History | Browse dated journal entries and append to an existing day | `/api/brain/daily-log*` |
| Share to Brain | Stage a shared link or text as a protected draft, then send it on confirmation | Keychain draft from the Share extension + `/api/brain/capture` from the app |
| Tasks | Queue a user task on one profile, optionally pinned to one assignable federated runner | `/api/instances/assignable` + `/api/cos/tasks` (list: `/api/cos/tasks/user`, older finished tasks: `view=completed`) |
| Actions | Render and invoke the current palette-safe server capability set | `/api/palette/manifest` |
| Settings | Control optional iCloud sync and explain transport, privacy, and project identity | Local preference + iCloud Keychain |

The selected Fleet instance is the explicit destination for Capture, Tasks, and Actions. PortDeck never fans a mutation out to every server implicitly. Tasks add a second, server-scoped choice: an optional assignable runner ID advertised by the selected profile. That ID is not a PortDeck profile UUID. A successful create means queued, not force-spawned or completed, and task descriptions and history are not persisted by PortDeck.

## Connection lifecycle

The optional [Tailcat transport](TAILCAT.md) pairs a full, privately exchanged
capability to the existing PortOS remote ingress on 5565. It uses an embedded Go
library and authenticated local proxy for API and remote-desktop traffic. Those
pairings, passwords, and the phone's stable client identity remain device-only;
they are excluded from fleet sync. Existing direct HTTP/HTTPS profiles follow
the lifecycle below. The first Tailcat release is an app-scoped prototype.
Device approval and revocation are set on the PortOS instance, not on the phone;
see [TAILCAT.md](TAILCAT.md) for what each server version supports.

1. Normalize the user-entered HTTP/HTTPS endpoint and default it to port 5555.
2. Call public `GET /api/system/health` without credentials.
3. Present the server's stable identity, display name, version, scheme, and auth requirement.
4. When required, collect the single PortOS password and validate it with `POST /api/auth/login`. For passwordless profiles verify access with `GET /api/instances`; current PortOS refuses it, so ask the user to set an instance password on the PortOS computer and discover again. Only older PortOS versions accept the passwordless profile.
5. Save the connection profile in SwiftData and the password under the profile's local UUID in Keychain.
6. Refresh health whenever Fleet opens, when the app returns from background while Fleet is shown (or the next time Fleet is selected; `inactive` such as Control Center does not count), or when the user pulls to refresh; on either return path, apply iCloud fleet sync before checking servers; treat a gated `401` as authoritative even if an older health response omitted `authRequired`.

When iCloud sync is enabled, PortDeck writes each direct profile and its password as separate synchronizable Keychain items. Deleted profiles leave a timestamped deletion record holding only the profile ID and dates. SwiftData remains the device-local working set. Disabling sync copies available passwords back into device-only Keychain items and stops profile synchronization; it does not erase the user's other iCloud Keychain copies. Removing a password while sync is off makes this device ignore the retained iCloud copy, so an edited endpoint never receives it; rejoining sync carries that removal along with the winning profile.

Automatic and manual sync requests share one scan. A serialized worker reconciles immutable profiles and handles Keychain I/O. The main actor rechecks revisions before applying the results to SwiftData. Edits, removal and opt-out cancel a pending scan. Once credential changes begin, they wait for reconciliation to finish.

See the [Fleet sync measurements](FLEET_SYNC_PERFORMANCE.md) for the simulator benchmark. Run the [two-phone iCloud Keychain release check](ICLOUD_FLEET_RELEASE_CHECK.md) to measure delivery and verify recovery on signed devices.

## Security boundaries

- A native `URLSession` sends no browser `Origin`, matching the PortOS native-client contract and its CSRF posture.
- Password-protected instances use a PortOS operator session from `POST /api/auth/login`, sent as `Authorization: Bearer` rather than through a shared cookie jar. HTTP Basic is not sent, because PortOS host control requires a session. Session tokens are device-only Keychain items keyed by profile endpoint. They are never synchronizable and never part of the synced fleet profile, and they are revoked when the profile is removed or its password or endpoint changes.
- Passwords are never persisted in SwiftData, UserDefaults, logs, or app state restoration. They use device-only Keychain items by default and synchronizable iCloud Keychain items only after explicit opt-in.
- Fleet metadata may use an app-scoped synchronizable Keychain item after the same opt-in. Brain entries, Daily Logs, action payloads, and POST content are never included in that fleet sync.
- API requests use an ephemeral `URLSession` without a URL cache, so instance responses and the session token in request headers are never written to disk.
- HTTP exists only to support the documented private-tailnet deployment shape. HTTPS still uses normal system trust; self-signed trust bypasses are intentionally absent.
- Peer credentials entered while creating a federation peer are sent to the selected PortOS server's existing federation credential store and are not retained by PortDeck.
- Remote desktop is available only when the PortOS instance password gate is enabled. The separate VNC password stays inside the non-persistent viewer and is not written to Keychain, SwiftData, or PortOS's REST API.
- Viewer paths must be relative `/remote-desktop` URLs and are rebuilt on the configured instance origin. PortDeck rejects a server response that attempts to navigate the embedded viewer to another origin.

## Audio boundary

Current dictation is transcribed on the phone and PortDeck sends text to the selected PortOS instance. A future audio capture mode may upload microphone audio directly to that selected, user-owned instance when the user explicitly starts or enables it. The client design does not require a PortDeck-operated server, third-party transcription service, or permanent local recording archive. The PortOS audio-ingest route, retention controls, and deletion semantics remain server-contract work.

## Adaptive action UI

The Actions tab deliberately consumes the live palette manifest instead of maintaining a hard-coded action list. PortDeck maps the manifest's JSON-schema subset as follows:

- `string` -> native text field or enum picker;
- `integer` / `number` -> numeric keyboard and client-side conversion;
- `boolean` -> toggle;
- required parameters -> validation before dispatch;
- `destructive: true` -> explicit confirmation.

This keeps safe new PortOS actions discoverable without an app release while preserving the server's whitelist as the authority.

### Readers vs. run forms

The manifest does not label actions read vs. write, so PortDeck infers it from the id. An action becomes a *reader* — a page that fetches the moment it opens — only when one of its id components is a read verb (`list`, `recent`, `search`, `status`, `today`, `now`, `digest`, …), none is a write verb (`set`, `start`, `sync`, `backup`, `mark`, `capture`, …), it declares no required parameters, and PortOS did not flag it destructive. Every condition earns its place: `timer_set` takes no required parameters and still creates a timer; `backup_now` and `feeds_mark_read` read half like queries; and generative actions such as `ui_ask` and `image_generate` must never spend a provider call because someone opened a page. Ids neither list recognizes fail closed to a manual Run form.

Because PortOS installs update independently of App Store releases, a new server-side read tool whose id misses the verb list degrades to a run form rather than misbehaving. A server-declared `readOnly` flag on `PALETTE_ACTIONS` would remove the guessing entirely; the heuristic should become the older-peer fallback once that exists.

Reader pages render the payload rather than only its `summary`: the primary collection in the response (`items`, `hits`, `goals`, `events`, …) becomes rows, long-form strings become passages, remaining scalars become facts, and the raw JSON stays one disclosure away. Their parameters move into a collapsed Options panel, and the result window widens either by editing the page-size parameter (`limit`, `count`, `max`) or by scrolling to the end of the list. PortOS clamps its own maximum, so a page that returns no more rows than the last one ends the list.

## Visual system

The interface uses system typography, grouped adaptive surfaces, and a restrained cyan-to-violet identity on a system background. Cyan represents reachability and active routing; violet represents invoked capabilities. Green, amber, and red are reserved for state. The icon depicts one control port connected to three server nodes, replacing the old brain/recording identity.

## Deferred architecture

MeatSpace POST data stays instance-local until PortOS ships a reconciliation path. PortDeck should read every configured instance directly until then. The optional Keychain fleet sync is limited to connection profiles and credentials; it is not a content-sync channel. When the planned iCloud JSON import contract exists, add a separate reconciliation service rather than making the fleet or credential models responsible for content sync.
