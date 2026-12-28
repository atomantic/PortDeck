# PortDeck implementation plan

## Status: Fleet foundation implemented

PortDeck is the iOS companion for PortOS. Its integration contract is PortOS [`docs/COMPANION_APP_API.md`](https://github.com/atomantic/PortOS/blob/main/docs/COMPANION_APP_API.md). It is no longer a session-recorder product.

## Completed: product identity and redesign

- [x] Keep `PortDeck` as the technical project/bundle identity and `PortOS` as the App Store display name
- [x] Replace the Recall information architecture, models, services, and app icon
- [x] Establish Fleet, Capture, Tasks, Actions, and Settings as the primary native surfaces
- [x] Keep `project.yml` as the generated Xcode project source of truth

## Completed: instance foundation

- [x] SwiftData model for endpoint, stable instance ID, local label, health metadata, and connection state
- [x] Add/edit/remove local instance connections
- [x] Pre-auth discovery through `GET /api/system/health`
- [x] Backward compatibility for the health payload before the companion fields land or a server restarts
- [x] Clear online, offline, checking, and password-required states

## Completed: authentication and transport

- [x] Per-instance password storage in the iOS Keychain
- [x] Optional fleet-profile and password sync through iCloud Keychain, disabled by default
- [x] PortOS operator sessions from `POST /api/auth/login`, sent as `Authorization: Bearer`, for protected PortOS instances (no HTTP Basic)
- [x] Device-only session tokens in the Keychain, never synced, renewed once after a 401 and revoked on profile removal or password/endpoint change
- [x] Password-free instances: current PortOS refuses their reads and writes, so the app asks the user to set an instance password on the PortOS computer (older PortOS versions still accept the connection)
- [x] User-entered HTTP and HTTPS endpoints with port 5555 defaults
- [x] HTTP ATS support for dynamic MagicDNS/Tailscale hosts without weakening TLS validation
- [x] Optional Tailcat prototype for private-address connections, with device-only pairings and passwords (#26)

## Completed: federation management

- [x] Read self identity, peers, and sync state from `/api/instances`
- [x] Rename the remote PortOS identity through `PUT /api/instances/self`
- [x] Add and remove peers
- [x] Make peer relationships mutual, probe reachability, and trigger sync
- [x] Enable/disable peers and toggle full-mirror mode
- [ ] Add native per-category selective-sync controls
- [ ] Resolve a saved MagicDNS fleet entry to its Tailscale IPv4 automatically when adding it as a server peer

## Completed: mobile capture and actions

- [x] Brain capture through the palette bridge
- [x] Typed Daily Log append through the structured direct route
- [x] On-device dictated Daily Log append through the same structured direct route
- [x] Load the live native action surface from `GET /api/palette/manifest`
- [x] Generate fields from each action's JSON parameter schema
- [x] Confirm actions PortOS marks destructive
- [x] Turn read-only palette actions into live pages that fetch on open, render the returned records, and page by parameter or by scrolling
- [x] Keep current dictation on-device and document direct-to-PortOS audio as an allowed future opt-in transport
- [ ] Upload audio directly to the active PortOS instance once its companion ingest endpoint exists
- [ ] Add a `readOnly` flag (and a `hasMore`/`total` result field) to PortOS's `PALETTE_ACTIONS` so PortDeck stops inferring reader vs. writer and end-of-list from id verbs and row-count deltas; keep the client heuristic as the older-peer fallback
- [ ] Extract the action fetch/page/latch state out of `ActionDetailView` into an `@Observable` runner so paging is unit-testable and reusable by a future dashboard widget

## Completed: native CoS tasks

- [x] Queue a user task on one explicitly selected PortOS profile
- [x] Load that profile's assignable federated runners and optionally pin by server instance ID
- [x] Preserve task drafts and routing intent across authentication, connectivity, validation, and duplicate errors
- [x] Support the Tasks surface in deterministic offline demo mode

## Completed: companion workflows

- [x] Review Hub: triage and snooze instance review items (#63, #64)
- [x] Queued task follow-up and draft retention when the selected queue changes (#63)
- [x] Browse Daily Log history and file Brain captures that need review (#67, #68)
- [x] Share extension: stage a link or text in protected drafts and confirm delivery to Brain (#66)
- [x] Daily Log reminders (#9)
- [x] Media job monitoring (#69)

## Next: MeatSpace POST companion

- [x] Phone-first multiplication practice drills with a 30-day progress count per instance (#65)
- [x] Local daily POST practice reminders (#65)
- [ ] Show POST configuration, recommendations, and detailed stats per instance (only the practice-entry count ships)
- [ ] Add non-multiplication POST training and testing sessions
- [ ] Send POST reminders through server push notifications once that plumbing exists
- [ ] Reconcile progress through iCloud JSON once the PortOS import endpoint exists

## Hardening before distribution

- [x] Add deterministic, offline demo data for App Store presentation
- [x] Add automated iPhone and iPad App Store screenshot capture
- [x] Align local TestFlight deployment with the MortalLoom release workflow
- [x] Exercise the full UI and screenshot flows on an updated CoreSimulator runtime
- [ ] Add accessibility and Dynamic Type snapshots for the five primary surfaces
- [ ] Test trusted Tailscale HTTPS and HTTP against multiple physical devices
- [ ] Decide whether the broad dynamic-host ATS allowance is acceptable for App Review or requires an HTTPS-only distribution posture
