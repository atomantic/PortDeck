# PortDeck

<p align="center">
  <img src="PortDeck.png" width="200" alt="PortDeck app icon" />
</p>

PortDeck is the native iOS companion for [PortOS](https://github.com/atomantic/PortOS). The Xcode product and bundle identity remain `PortDeck`; the installed app is displayed as **PortOS**.

The app is now fleet-first. It connects directly to one or more PortOS instances over a private network, keeps PortOS passwords in the iOS Keychain, and uses the live PortOS API. Existing Tailscale connections remain supported. An optional [Tailcat prototype](docs/TAILCAT.md) adds encrypted, app-scoped fleet connections without a Tailscale account or hosted coordination server. Direct fleet profiles/passwords can opt into iCloud Keychain sync; Tailcat pairings and passwords remain device-only.

## What works now

- Add HTTP or HTTPS PortOS endpoints by MagicDNS name or Tailscale IP on port 5555
- Optionally pair a full Tailcat address to the isolated PortOS ingress on port 5565, including HTTPS; the Tailcat viewer requires an explicit server capability
- Discover identity and auth posture through public `GET /api/system/health`
- Keep multiple instance profiles in SwiftData and choose the active capture/action target
- Store each PortOS password separately in Keychain and authenticate with a PortOS operator session: PortDeck signs in through `POST /api/auth/login` and sends the session as `Authorization: Bearer` on every request to that instance. The session token stays in this device's Keychain, is never synced, and is revoked when the instance is removed or its password or endpoint changes. HTTP Basic is not used. The integration contract is PortOS [`docs/COMPANION_APP_API.md`](https://github.com/atomantic/PortOS/blob/main/docs/COMPANION_APP_API.md).
- Current PortOS needs an instance password: without one it refuses almost every request from another device, including adding it to the fleet
- Optionally sync fleet profiles and passwords between the user's devices through iCloud Keychain
- Inspect the active server's federation topology
- Add, connect, probe, sync, enable/disable, full-mirror, and remove federation peers
- View and control a configured PortOS machine through a full-screen VNC session with touch pointer and software-keyboard controls
- Capture typed or on-device dictated text to Brain and Daily Log
- Browse dated journal entries, append to an existing day and file Brain captures that need review
- Save a link or selected text through the iOS share sheet, then confirm the destination in PortOS
- Open a Fleet instance to snooze Review Hub items, practice POST multiplication with an optional daily reminder, or monitor media jobs
- Queue a native CoS user task to one configured profile, optionally pinned to a server-advertised federated runner, and track its status from the receipt or recent tasks
- Load `/api/palette/manifest` and generate native forms for the server's palette-safe actions
- Open read-only actions (recent Brain entries, goals, PM2 status, calendar, …) as live pages that fetch on open, render the returned records, and widen the window by parameter or by scrolling
- Handle older PortOS health payloads that predate `name` and `authRequired`

The previous Recall session-recording, audio-retention, analysis, and memory-extraction product has been removed. The new privacy boundary still permits a future explicit capture mode that uploads audio directly to the selected user-owned PortOS instance for processing; PortDeck does not require a PortDeck-operated relay service.

## Share to Brain

In Safari or another app, share one web link or a text selection to **PortOS**. For a bookmark, add an optional note. **Save draft** leaves the item on this device. Open PortOS, check the destination name and address, then choose **Send to Brain**. A repository link can cause PortOS to clone the repository. If delivery is uncertain, check Brain before retrying.

The app and its Share extension use a dedicated Keychain access group for pending drafts. Both targets need the same signing team. Drafts expire after 24 hours and are removed on the next access. The extension has no access to the app’s operator sessions, passwords or Tailcat pairings.

## Test against a native PortOS instance

1. Make sure the iPhone and the PortOS machine are signed into the same Tailscale network.
2. Start or restart PortOS so the companion API described in [`docs/COMPANION_APP_API.md`](https://github.com/atomantic/PortOS/blob/main/docs/COMPANION_APP_API.md) is active.
3. Set an instance password. PortOS has none by default and accepts the first one only from a browser on the PortOS computer itself: open `http://localhost:5555` there (`http://localhost:5553` when HTTPS is on) and go to **Settings → Security**.
4. Confirm the endpoint from another tailnet device:

   ```bash
   curl http://your-portos-host.tailnet.ts.net:5555/api/system/health
   # or, when PortOS TLS is enabled:
   curl https://your-portos-host.tailnet.ts.net:5555/api/system/health
   ```

   The response should include `instanceId`, `name`, `authRequired`, `scheme`, and `version`. PortDeck also supports the older response while a server is awaiting restart.

5. Build the native dependency (Go 1.27.3+), generate the project, and run it from Xcode:

   ```bash
   ./scripts/build_tailcat_bridge.sh
   xcodegen generate
   open PortDeck.xcodeproj
   ```

6. In the Fleet tab, tap **Add an instance**, choose HTTP or HTTPS, enter the MagicDNS host or Tailscale IP, and keep port `5555` unless that instance is configured differently.
7. When PortDeck shows the password field, enter that instance's PortOS password. PortDeck checks it by signing in, which opens one operator session for this device; `GET /api/auth/sessions` on the instance lists it. The password is written to this device's Keychain by default, and the session token always stays device-only. If it shows **No password set**, current PortOS refuses **Add to fleet**: finish step 3, then tap **Discover PortOS** again.
8. To share fleet profiles and passwords with another device on the same Apple Account, enable **Sync fleet and passwords** in Settings. This is optional and requires iCloud Keychain on each participating device.

The Tasks tab uses the selected profile's credential for `GET /api/instances/assignable` and exactly one `POST /api/cos/tasks`. The profile is the direct HTTP destination; the optional **Run on** value is a PortOS-provided federated `instanceId` inside that profile. **Any instance** omits the pin and leaves normal first-claim routing to PortOS. PortDeck does not broadcast, force-spawn, or persist task descriptions or history.

### Remote desktop host setup

Remote desktop requires the PortOS instance password gate and a local VNC server. On each PortOS machine, run:

```bash
npm run setup:remote-desktop
```

On macOS, enable **Remote Management** and **VNC viewers may control screen with password** when System Settings opens. Use a unique VNC password—not the macOS login or PortOS instance password. PortDeck asks for that password inside the viewer and does not store it. PortOS creates a short-lived viewer token and proxies the session only to its loopback VNC port.

For HTTP tailnet endpoints, PortDeck deliberately permits dynamic cleartext hosts through App Transport Security; iOS cannot express arbitrary user-entered MagicDNS names as static exception domains. For HTTPS, use a certificate trusted by iOS (the PortOS Tailscale certificate path). PortDeck does not bypass TLS validation for self-signed certificates.

## Development

`project.yml` is the source of truth for the generated project.

```bash
./scripts/build_tailcat_bridge.sh
xcodegen generate

xcodebuild build \
  -project PortDeck.xcodeproj \
  -scheme PortDeck \
  -destination "platform=iOS Simulator,id=$(python3 scripts/select_ios_simulator.py)" \
  CODE_SIGNING_ALLOWED=NO

# Local fast unit-test loop (bridge and project already built above).
./scripts/test-native.sh --project-ready --unit-only
# Complete local release test gate (unit suite and both offline UI contracts).
./scripts/test-native.sh --project-ready
```

For standalone tests without prebuilding dependencies, omit `--project-ready`;
the existing Tailcat fingerprint check and XcodeGen prepare the project.
Use `--only-testing PortDeckTests/SomeTestSuite` for focused iteration, then
run the complete applicable gate before shipping. The local deploy command
still runs both the complete unit suite and two offline App Review UI
entry-point tests, except when its existing explicit skip flag is supplied.

The script selects one exact available iPhone simulator, prefers shutdown
stock-name devices, uses checkout-local DerivedData, limits Xcode jobs and
disables parallel XCTest workers. Use `--simulator-id YOUR_UDID` (or
`PORTDECK_TEST_SIMULATOR_ID=YOUR_UDID` for local deploy). It automatically
uses an installed slashdo native lane from the standard Codex, Claude or
OpenCode location, or `SLASHDO_NATIVE_XCODE=/path/to/native-xcode.sh`.
An invalid explicit helper path fails rather than silently bypassing the
queue. Without slashdo, direct Xcode fallback remains available, warns no
host-wide lock is held and never explicitly boots, shuts down or erases
devices; Xcode may leave a simulator booted. Do not run concurrent fallback
native jobs. The hosted signed test runner, phase timeouts, coverage and
tested-tree gate are unchanged.

See [docs/PORTDECK_DESIGN.md](docs/PORTDECK_DESIGN.md) for the product structure and client architecture, and [docs/TAILCAT.md](docs/TAILCAT.md) for private pairing, security boundaries, server prerequisites, and native transport tests.

## Demo data and App Store screenshots

Add the `-demo-data` launch argument in Xcode to run PortDeck with a deterministic, in-memory fleet. Demo mode contains three connected PortOS instances, federation peers, remote-desktop status, capture text, and palette actions. It uses a simulated API transport and no-op credential/cloud stores, so it does not contact the network, Keychain, or iCloud.

The screenshot workflow is adapted from MortalLoom and automatically selects installed App Store-sized iPhone and iPad simulators:

```bash
./take_screenshots.sh
./take_screenshots.sh --iphone-only
./take_screenshots.sh --ipad-only
./take_screenshots.sh --screen 03_capture
```

It generates eight English screenshots per device under `screenshots/en/`, fixes the simulator status bar at 9:41, and always launches the app with demo data. Full captures stage each device in a fresh directory and replace only that device’s English set after the capture succeeds, removing retired images. A failed capture leaves its previous set intact. `--screen` updates only the selected image and preserves the rest; `--iphone-only` and `--ipad-only` leave the other device untouched. Temporary capture directories are removed on exit. Screenshot output and transient configuration are gitignored.

Run the screenshot publishing regression tests without simulators or Apple credentials with `python3 -m unittest discover -s scripts -p 'test_screenshot_capture.py'`.

## Product identity

- Xcode project and target: `PortDeck`
- Bundle ID: `net.shadowpuppet.PortDeck`
- URL scheme: `portdeck://` (including `portdeck://tasks`)
- App Store display name: `PortOS`
- Minimum deployment target: iOS 17.0

## Deferred server-dependent layers

- Full MeatSpace POST modules: configuration, recommendations, non-multiplication training and testing sessions, and stats beyond the practice-entry count. Multiplication drills, the 30-day count, and local reminders already work (see [What works now](#what-works-now)).
- Server push notifications for POST reminders. Local reminders already work.
- Cross-instance POST progress reconciliation through the planned iCloud JSON import contract
- Direct audio upload once PortOS exposes a companion audio-ingest contract

## Deployment

`./deploy.sh` performs the MortalLoom-standard local TestFlight workflow. It requires a clean working tree and the App Store Connect credentials in `.env`, runs tests unless `--skip-tests` is supplied, allocates a build number temporarily, makes a signed App Store archive, uploads through `altool --upload-package`, and restores tracked build metadata on success or failure. It never commits or pushes.

The deployment scripts need only `python3` (3.9 or newer, including the macOS system
Python) and its standard library; there is nothing to install. Before building,
`deploy.sh` checks the app icon, and CI runs the same check on every pull request.
Export the icon as an RGB PNG at the size in the asset catalog (1024×1024), with
transparency and interlacing turned off. App Store Connect rejects icons with an alpha
channel. Run the script tests with
`python3 -m unittest discover -s scripts -p 'test_*.py'`. An existing `.venv-deploy`
directory is no longer used and can be deleted.

Merges/pushes to `main` (also `testflight` and `release/**`) run CI first, then
a serialized TestFlight deployment using the existing repository secrets. A push
that changes only the files listed under [Required PR check](#required-pr-check)
runs no native tests and does not start a release. A later push of only those
files does not retry a failed or cancelled deployment; run the workflow by hand
from the Actions tab (`workflow_dispatch` on `main`), which always tests and
deploys. Before creating signing material or building the native transport, deployment checks the explicit release export metadata. A non-exempt declaration without a resolved Apple-issued code fails visibly with operator action in issue #33; this presence check does not determine legal classification or Apple approval. The
deployment reads Apple's existing build numbers and selects the next integer
above both those records and `project.yml`; no build-number commit or recursive
workflow is needed. It signs automatically, uploads, and waits up to 30 minutes
for Apple processing. A pending/failed result is visible in the job summary.
Do not run `deploy.sh` concurrently with hosted deployment: choose one delivery
route for a release. The local workflow remains available for manual releases;
its upload does not require a Git push or a branch protection bypass. It also waits
for Apple processing; if that wait reports a failure, inspect TestFlight before
retrying an already submitted upload.

### CI signing identity

Hosted deployment archives with automatic signing, which needs a persistent
Apple Development identity on the runner. Without one, every run asks Apple to
mint a new certificate and the team eventually hits Apple's certificate limit
(issue #51). The `cd` job therefore imports a dedicated identity into a temporary
keychain before archiving and deletes it afterward. Two repository secrets are required:

- `BUILD_CERTIFICATE_BASE64`: base64 of the `.p12` (`base64 -i ci-dev.p12 | pbcopy`).
- `P12_PASSWORD`: the password used when exporting the `.p12`.

The job fails early with a job-summary note naming whichever secret is empty.

One-time operator setup:

1. At developer.apple.com, Certificates, revoke the stale `Apple Development: Created via API` certificates left by earlier CI runs. Keep certificates owned by people.
2. Create one Apple Development certificate dedicated to CI, then export it with its private key as a `.p12` from Keychain Access.
3. Add the two secrets above, then run the workflow from the Actions tab (`workflow_dispatch` on `main`) to redeliver without a placeholder commit.

Apple Development certificates expire after one year. Rotate yearly: create a new
CI certificate, export it, update both secrets, and revoke the old certificate.

Hosted upload calls `scripts/upload_testflight.sh` directly via `xcrun altool`
(the same script `deploy.sh` uses), so the App Store Connect private key never
passes through a third-party action. It uploads once and the following read-only
step checks Apple processing, without changing beta descriptions, feedback
contacts, encryption answers, or tester groups.

The manual workflow uses the same Apple-backed build-number allocator, so a local
release after a hosted release uses the latest build visible to Apple even though
`project.yml` retains its baseline. Wait until Apple lists a submitted build before
starting another deployment.

### Required PR check

Set a main-branch rule requiring the single **Build & Test** check from GitHub
Actions. Leave “Require branches to be up to date before merging” off, and do
not require the TestFlight deployment job. No owner bypass is needed by
`deploy.sh`; ordinary PRs must satisfy the check. The gate runs portable script
tests on Linux and requires successful native iOS validation for every change,
with two exceptions: a push whose files a pull request run already tested
(below), and changes confined to these regular files, which skip native tests
and do not start a release:

- `.quality.json`
- `AGENTS.md`, `CHANGELOG.md`, `CLAUDE.md`, `PLAN.md`, `PRIVACY.md` and `README.md` at the repository root
- Markdown files under `.claude/` and `docs/`

Unknown paths (including `APP_STORE_METADATA.md`, which the listing script
reads), mixed changes, native-file renames/deletions, and workflow changes
require native validation. Pushes compare the previous branch tip with the new
one, and count as app changes when that tip is unavailable, such as on a new
branch. Manual runs always execute native validation before the independent
deployment job.

When the native job passes on a pull request, its last step uploads a
`native-ok-<tree>` artifact, kept for 7 days, naming the Git tree of the merge it
tested. A push to `main`, `testflight` or `release/**` whose tree has such a
marker skips the native job and still deploys. Merging a pull request that was
tested against an older base produces a different tree (unless the files happen
to match), so the tests run again. They also run when the marker is expired or
was uploaded from a fork, when the run that uploaded it is not a pull request
run of this workflow with a successful native job, or when the lookup fails. The marker does not cover
anything outside the tree, such as a newer runner image or a changed repository
variable; run the workflow by hand to test those.
